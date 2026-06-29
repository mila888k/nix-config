#!/usr/bin/env bash
# compute-tune -- map hardware and tune a NixOS box for heavy ML training
#
# Subcommands:
#   map [FILE]   Inventory every relevant component (CPU, board, BIOS, RAM,
#                GPU, NVMe, PCIe, NUMA, sensors). Prints to stdout, and also
#                writes a Markdown report to FILE if given.
#   bios         Print a vendor-aware BIOS/firmware checklist tuned for pure
#                compute throughput. (Firmware can't be set from Linux, this
#                is the list to apply by hand in setup.)
#   voltage      Show current power/voltage state and undervolt guidance.
#   tune         Apply safe runtime optimizations (needs root). Drives the
#                `tuned` optimization daemon plus governor/GPU/kernel knobs.
#                Use --dry-run to only print what would happen.
#   nixos        Print a declarative NixOS module that makes the runtime
#                tuning persistent (drop it into hosts/<host>/).
#   all          map + bios + voltage (read-only overview). Default.
#
# Notes:
# - Several inventory probes (dmidecode) need root; re-run with sudo for the
#   full picture. Everything degrades gracefully without it.
# - GPU vendor tools (nvidia-smi / rocm-smi) come from the driver, not this
#   package, and are used only if present on PATH.

self="compute-tune"

# ---- output helpers ---------------------------------------------------------

if [ -n "${NO_COLOR:-}" ] || [ ! -t 1 ]; then
  bold='' dim='' reset=''
else
  bold=$'\e[1m' dim=$'\e[2m' reset=$'\e[0m'
fi

section() { printf '\n%s== %s ==%s\n' "$bold" "$1" "$reset"; }
note() { printf '%s» %s%s\n' "$dim" "$1" "$reset"; }
have() { command -v "$1" >/dev/null 2>&1; }
is_root() { [ "$(id -u)" -eq 0 ]; }

# Run a privileged probe (dmidecode etc). Print its output; if it produced
# nothing and we're not root, hint that root is needed instead of erroring.
priv() {
  local out
  out="$("$@" 2>/dev/null)" || true
  if [ -n "$out" ]; then
    printf '%s\n' "$out"
  elif ! is_root; then
    note "needs root for full detail: sudo $self map  (${1})"
  fi
}

# ---- detection --------------------------------------------------------------

cpu_vendor() {
  if have lscpu; then
    lscpu | awk -F: '/Vendor ID/ {gsub(/ /,"",$2); print $2; exit}'
  fi
}

gpu_vendors() {
  if have lspci; then
    lspci 2>/dev/null | grep -Ei 'vga|3d controller|display controller' || true
  fi
}

has_nvidia() { gpu_vendors | grep -qi nvidia; }
has_amd_gpu() { gpu_vendors | grep -Eqi 'amd|ati|radeon|advanced micro devices'; }

# ---- map --------------------------------------------------------------------

cmd_map() {
  local outfile="${1:-}"

  section "Host"
  printf 'Hostname : %s\n' "$(uname -n)"
  printf 'Kernel   : %s\n' "$(uname -sr)"
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    printf 'OS       : %s\n' "$(. /etc/os-release && echo "${PRETTY_NAME:-$NAME}")"
  fi

  section "CPU"
  if have lscpu; then
    lscpu | grep -E \
      'Model name|^Architecture|Socket|Core\(s\) per|Thread\(s\) per|^CPU\(s\)|NUMA node\(s\)|Max MHz|Min MHz|L3 cache|Flags' \
      | sed -E 's/Flags:.*(avx512[a-z0-9_ ]*|avx2|amx[a-z_ ]*).*/Flags (ML-relevant): \1.../' || true
  fi
  priv dmidecode -t processor | grep -E 'Socket Designation|Max Speed|Current Speed' || true

  section "Motherboard / BIOS"
  priv dmidecode -t baseboard | grep -E 'Manufacturer|Product Name|Version' || true
  priv dmidecode -t bios | grep -E 'Vendor|Version|Release Date|BIOS Revision' || true

  section "Memory (DIMM topology)"
  if have free; then free -h; fi
  priv dmidecode -t memory | grep -E 'Number Of Devices|Maximum Capacity|Size: [0-9]|Type:|Speed:|Configured Memory Speed|Locator:|Rank' || true
  note "for ML, all channels should be populated symmetrically at rated (XMP/EXPO) speed"

  section "GPU(s)"
  gpu_vendors
  if have nvidia-smi; then
    printf '\n'
    nvidia-smi --query-gpu=index,name,memory.total,power.limit,power.max_limit,clocks.max.sm,pcie.link.gen.max,pcie.link.width.max \
      --format=csv 2>/dev/null || nvidia-smi || true
  elif have rocm-smi; then
    printf '\n'
    rocm-smi --showproductname --showmeminfo vram --showpower 2>/dev/null || true
  else
    note "no GPU vendor tool on PATH (nvidia-smi/rocm-smi); install the driver to read clocks/power"
  fi

  section "PCIe link (GPU lanes)"
  if have lspci; then
    # LnkCap/LnkSta show negotiated gen+width; full detail needs root.
    while IFS= read -r slot; do
      [ -n "$slot" ] || continue
      lspci -s "$slot" 2>/dev/null | head -1 || true
      local detail
      detail="$(lspci -vv -s "$slot" 2>/dev/null | grep -E 'LnkCap:|LnkSta:' | sed 's/^/  /' || true)"
      if [ -n "$detail" ]; then
        printf '%s\n' "$detail"
      elif ! is_root; then
        note "needs root for negotiated PCIe link: sudo $self map"
      fi
    done < <(lspci 2>/dev/null | grep -Ei 'vga|3d controller' | awk '{print $1}')
    note "x16 at the GPU's max gen (e.g. 16GT/s gen4, 32GT/s gen5) is what you want"
  fi

  section "Storage (training data / checkpoints)"
  if have lsblk; then
    lsblk -d -o NAME,MODEL,SIZE,ROTA,TRAN,MOUNTPOINTS 2>/dev/null || lsblk
  fi
  if have nvme; then
    printf '\n'; nvme list 2>/dev/null || true
  fi

  section "NUMA / topology"
  if have lscpu; then lscpu | grep -E 'NUMA' || true; fi
  if have numactl; then printf '\n'; numactl --hardware 2>/dev/null || true; fi
  if have lstopo-no-graphics; then
    printf '\n'; lstopo-no-graphics --no-io 2>/dev/null || true
  fi

  section "Thermals / sensors"
  if have sensors; then sensors 2>/dev/null || true; else note "lm_sensors not available"; fi

  if [ -n "$outfile" ]; then
    note "writing Markdown report to $outfile"
    {
      echo "# Hardware map -- $(uname -n) -- $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
      echo
      echo '```'
      # Re-run colorless (NO_COLOR), without an outfile, so it can't recurse.
      NO_COLOR=1 "$0" map 2>&1
      echo '```'
    } >"$outfile" || note "could not write $outfile"
  fi
}

# ---- bios -------------------------------------------------------------------

cmd_bios() {
  local v
  v="$(cpu_vendor)"

  section "BIOS / firmware checklist -- pure compute (apply in setup)"
  cat <<'EOF'
General (any board):
  [ ] Power/Performance profile  -> Maximum Performance (disable any Eco mode)
  [ ] Memory XMP / EXPO / DOCP    -> Enabled, Profile 1 (run RAM at rated speed)
  [ ] Above 4G Decoding          -> Enabled        (required for big-VRAM/multi-GPU)
  [ ] Re-Size BAR Support        -> Enabled        (let CPU map full VRAM; big win)
  [ ] PCIe link speed            -> Force max Gen (Gen4/Gen5), not "Auto", x16
  [ ] CSM / Legacy boot          -> Disabled (pure UEFI)
  [ ] Spread Spectrum            -> Disabled (clock stability under sustained load)
  [ ] Fan curve                  -> Performance / full speed (24/7 sustained load)
  [ ] SMT / Hyper-Threading      -> Enabled (throughput workload)
  [ ] IOMMU (VT-d / AMD-Vi)      -> Disabled UNLESS you do GPU passthrough/vfio
                                    (off removes a DMA translation layer)
  [ ] Deep C-states (C6/package) -> Disabled for steady clocks; leave on if you
                                    care about idle power between jobs (trade-off)
EOF

  case "$v" in
    GenuineIntel)
      section "Intel-specific"
      cat <<'EOF'
  [ ] Long Duration Power Limit (PL1) = PL2 = chip max (no throttling ceiling)
  [ ] Power Limit Time Window (Tau)   -> max (sustain turbo indefinitely)
  [ ] AVX / AVX-512 offset            -> 0 if cooling allows (no clock drop on AVX)
  [ ] Intel SpeedShift (HWP)          -> Enabled
  [ ] Turbo Boost                     -> Enabled
  [ ] C1E                             -> Disabled (latency-consistent boost)
EOF
      ;;
    AuthenticAMD)
      section "AMD-specific"
      cat <<'EOF'
  [ ] Precision Boost Overdrive (PBO) -> Enabled / Advanced
  [ ] Curve Optimizer                 -> Negative offset (per-core undervolt;
                                         start -15, validate stability) = more
                                         sustained boost + lower temps
  [ ] EXPO                            -> Enabled
  [ ] Infinity Fabric (FCLK)          -> 1:1 with memory (UCLK=MCLK) for latency
  [ ] Global C-state Control          -> Disabled for latency, Auto for idle power
  [ ] SMT                             -> Enabled
EOF
      ;;
    *)
      note "CPU vendor undetected (run as root for dmidecode); see both vendor lists above"
      ;;
  esac

  if has_nvidia || has_amd_gpu; then
    section "GPU-related firmware"
    echo "  [ ] Re-Size BAR + Above 4G Decoding -> Enabled (re-stated: critical for GPU compute)"
    has_nvidia && echo "  [ ] (NVIDIA) confirm BAR1 size with: nvidia-smi -q | grep -A3 'BAR1'"
  fi
}

# ---- voltage ----------------------------------------------------------------

cmd_voltage() {
  section "Current power / voltage state"
  if have sensors; then
    sensors 2>/dev/null | grep -Ei 'vcore|vdd|power|in[0-9]|°C' || sensors 2>/dev/null || true
  fi
  if have nvidia-smi; then
    printf '\n[GPU power]\n'
    nvidia-smi --query-gpu=name,power.draw,power.limit,power.max_limit,power.min_limit,temperature.gpu \
      --format=csv 2>/dev/null || true
  elif have rocm-smi; then
    printf '\n[GPU power]\n'
    rocm-smi --showpower --showtemp 2>/dev/null || true
  fi

  section "Undervolt guidance (perf/watt for sustained training)"
  cat <<'EOF'
CPU:
  - The reliable undervolt path is BIOS, not Linux. On AMD use Curve Optimizer
    (negative per-core offset). On Intel, software undervolt (intel-undervolt)
    is blocked by the Plundervolt mitigation on most post-2019 CPUs -- use the
    BIOS adaptive/offset voltage instead.
  - Goal: same boost clocks at lower voltage -> lower temps -> higher sustained
    all-core clock under a 24/7 training load.

GPU (the bigger lever for ML):
  - NVIDIA: cap the board power, you usually keep ~95-97% of throughput at
    70-80% power, and the silicon stays cooler/quieter:
        sudo nvidia-smi -pm 1                 # persistence mode
        sudo nvidia-smi -pl <watts>           # e.g. 80% of power.max_limit
        sudo nvidia-smi -lgc <min>,<max>      # optional: lock SM clock band
    A locked clock + power cap gives very repeatable step times.
  - AMD: use `rocm-smi --setpoweroverdrive <W>` / `--setperflevel high`, or
    CoreCtrl for a curve undervolt.
  - Always validate with a real training run + an eval-loss/throughput check;
    undervolt instability shows up as NaNs/ECC errors, not crashes.
EOF
}

# ---- tune -------------------------------------------------------------------

cmd_tune() {
  local dry=false
  [ "${1:-}" = "--dry-run" ] && dry=true

  if ! is_root && ! $dry; then
    echo "$self tune needs root. Try: sudo $self tune   (or: $self tune --dry-run)" >&2
    return 1
  fi

  do_() {
    if $dry; then
      printf '  would run: %s\n' "$*"
    else
      printf '  + %s\n' "$*"
      "$@" || note "failed (continuing): $*"
    fi
  }
  write_() { # write_ <value> <file>
    if $dry; then
      printf '  would write %s -> %s\n' "$1" "$2"
    elif [ -w "$2" ] || is_root; then
      printf '  + echo %s > %s\n' "$1" "$2"
      echo "$1" >"$2" 2>/dev/null || note "could not write $2"
    fi
  }

  section "CPU: performance governor + shallow idle"
  if have cpupower; then
    do_ cpupower frequency-set -g performance
  else
    for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
      [ -e "$g" ] && write_ performance "$g"
    done
  fi

  section "Kernel VM: hugepages + NUMA + swap for pinned compute"
  write_ always /sys/kernel/mm/transparent_hugepage/enabled
  write_ 0 /proc/sys/kernel/numa_balancing
  if have sysctl; then do_ sysctl -w vm.swappiness=10; fi

  section "GPU: persistence + lock power/clocks at max"
  if have nvidia-smi; then
    do_ nvidia-smi -pm 1
    local maxpl
    maxpl="$(nvidia-smi --query-gpu=power.max_limit --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -d ' ' || true)"
    if [ -n "$maxpl" ]; then
      note "max power limit is ${maxpl}W -- setting to max for raw throughput"
      note "for best perf/watt instead, cap to ~80%: sudo $self ... then nvidia-smi -pl \$((maxpl*8/10))"
      do_ nvidia-smi -pl "${maxpl%.*}"
    fi
  elif have rocm-smi; then
    do_ rocm-smi --setperflevel high
  else
    note "no GPU vendor tool on PATH; skipping GPU tuning"
  fi

  section "tuned: machine optimization daemon"
  if have tuned-adm; then
    note "applying a compute-throughput profile via tuned"
    if tuned-adm list 2>/dev/null | grep -q accelerator-performance; then
      do_ tuned-adm profile accelerator-performance
    else
      do_ tuned-adm profile throughput-performance
    fi
    do_ tuned-adm active
  else
    note "tuned not running. Enable it declaratively (see: $self nixos) -> services.tuned.enable = true"
  fi

  section "Done"
  note "make this persistent declaratively instead of per-boot: $self nixos"
}

# ---- nixos ------------------------------------------------------------------

cmd_nixos() {
  section "Declarative NixOS module (drop into hosts/<host>/compute.nix and import it)"
  cat <<'EOF'
# Pure-compute / ML-training tuning, made persistent across reboots.
# Pairs with the runtime knobs from `compute-tune tune`.
{pkgs, ...}: {
  # tuned: the machine-optimization daemon. accelerator-performance disables
  # deep C-states, pins the performance governor, and tunes the VM for
  # GPU compute throughput.
  services.tuned = {
    enable = true;
    settings.TUNED_PROFILE = "accelerator-performance";
  };

  # NVIDIA: persistence mode + max power on boot (drop the --power-limit line,
  # or set it to ~80% of max, if you want best perf/watt over raw throughput).
  systemd.services.nvidia-compute-tune = {
    description = "Lock NVIDIA GPUs for sustained training";
    after = ["multi-user.target"];
    wantedBy = ["multi-user.target"];
    serviceConfig.Type = "oneshot";
    serviceConfig.ExecStart = let
      smi = "${pkgs.linuxPackages.nvidia_x11.bin or config.boot.kernelPackages.nvidiaPackages.stable.bin}/bin/nvidia-smi";
    in "${smi} -pm 1";
  };

  # Kernel/VM knobs for pinned compute.
  boot.kernel.sysctl = {
    "vm.swappiness" = 10;
    "kernel.numa_balancing" = 0;
  };
  # Steadier clocks/latency for throughput jobs. pcie_aspm=off keeps PCIe links
  # at full power; idle=nomwait avoids deep C-state wakeups. Drop these if you
  # care about idle power between jobs.
  boot.kernelParams = ["transparent_hugepage=always" "pcie_aspm=off"];

  # Performance governor at the platform level.
  powerManagement.cpuFreqGovernor = "performance";

  # Handy CLIs for inspecting/tuning by hand.
  environment.systemPackages = with pkgs; [tuned cpupower nvtopPackages.full];
}
EOF
  note "remember XMP/EXPO, Re-Size BAR and the PL1=PL2 settings live in BIOS, not here -- run: $self bios"
}

# ---- dispatch ---------------------------------------------------------------

usage() {
  sed -n '2,30p' "$0" 2>/dev/null | sed 's/^# \{0,1\}//'
  printf '\nUsage: %s {map [FILE]|bios|voltage|tune [--dry-run]|nixos|all}\n' "$self"
}

case "${1:-all}" in
  map) shift; cmd_map "${1:-}" ;;
  bios) cmd_bios ;;
  voltage) cmd_voltage ;;
  tune) shift; cmd_tune "${1:-}" ;;
  nixos) cmd_nixos ;;
  all) cmd_map; cmd_bios; cmd_voltage
       section "Next steps"
       note "apply runtime knobs:    sudo $self tune        (preview: $self tune --dry-run)"
       note "make it persistent:     $self nixos" ;;
  -h|--help|help) usage ;;
  *) echo "unknown subcommand: $1" >&2; usage; exit 1 ;;
esac

# Map the machine's hardware and suggest/apply BIOS + voltage + runtime
# optimizations for a pure-compute box running heavy ML training.
# compute-tune {map [FILE]|bios|voltage|tune [--dry-run]|nixos|all}
{
  lib,
  writeShellApplication,
  coreutils,
  gawk,
  gnugrep,
  gnused,
  util-linux,
  dmidecode,
  pciutils,
  lm_sensors,
  nvme-cli,
  hwloc,
  numactl,
  tuned,
  linuxPackages,
}:
(writeShellApplication {
  name = "compute-tune";
  runtimeInputs = [
    coreutils
    gawk
    gnugrep
    gnused
    util-linux
    dmidecode
    pciutils
    lm_sensors
    nvme-cli
    hwloc
    numactl
    tuned
    linuxPackages.cpupower
  ];
  # Driver tools (nvidia-smi / rocm-smi) are picked up from the system PATH
  # when present; writeShellApplication prepends runtimeInputs but keeps $PATH.
  text = builtins.readFile ./compute-tune.sh;
  meta = with lib; {
    description = "Map hardware and tune a NixOS box for heavy ML training";
    license = licenses.mit;
    platforms = platforms.linux;
    mainProgram = "compute-tune";
  };
})

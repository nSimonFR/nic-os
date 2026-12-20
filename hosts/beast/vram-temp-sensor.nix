# GDDR6X memory junction + GPU hotspot temperatures for the 3080 Ti, which nvidia-smi
# does not report. nv-sensors-extra is a small read-only hwmon module (readl on BAR0,
# no PCI driver claimed; same registers as the gddr6 tool) that only attaches to GPUs
# already bound to the nvidia driver. Values show up in `sensors` and in Beszel's
# temperature chart: temp1 core, temp2 hotspot, temp3 memory junction.
# Why: the Xid 175 hangs tracked VRAM heat at full memory clock; after the 2026-12-20
# FE repad (-12 C) the stock-clock hang recipe passes. Keep watching it here.
{ config, pkgs, ... }:
let
  inherit (config.boot.kernelPackages) kernel;
  nv-sensors-extra = config.boot.kernelPackages.callPackage (
    { stdenv, kernelModuleMakeFlags }:
    stdenv.mkDerivation {
      pname = "nv-sensors-extra";
      version = "1.2-unstable-2026-11-22";
      # no-renovate: a kernel module poking GPU registers; bump it by hand after reading the diff.
      src = pkgs.fetchFromGitHub {
        owner = "nsforth";
        repo = "nv-sensors-extra";
        rev = "64126537f661b3d7eee55bcad77e3de64a71e73f";
        hash = "sha256-0RLi7PFhul9ZD3Ag1Uc/FHqmJxK03+Wi/q2lC3YC9X8=";
      };
      nativeBuildInputs = kernel.moduleBuildDependencies;
      makeFlags = kernelModuleMakeFlags ++ [
        "KERNELRELEASE=${kernel.modDirVersion}"
        "KDIR=${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
        "INSTALL_MOD_PATH=${placeholder "out"}"
        "INSTALL_MOD_DIR=extra"
        "DEPMOD=true"
      ];
      # kbuild's modules_install signs the module and writes the .ko.cer that
      # the kernel-modules aggregator expects (a plain copy broke the build).
      installFlags = [
        "-C"
        "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
        "M=$(PWD)"
      ];
      installTargets = [ "modules_install" ];
    }
  ) { };
in
{
  boot.extraModulePackages = [ nv-sensors-extra ];
  boot.kernelModules = [ "nv-sensors-extra" ];
  # It only attaches to GPUs the nvidia driver already owns: load nvidia first.
  boot.extraModprobeConfig = "softdep nv-sensors-extra pre: nvidia";
}

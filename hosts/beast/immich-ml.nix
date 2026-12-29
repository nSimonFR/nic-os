# Immich machine learning (CLIP + faces) on the RTX 3080 Ti; the rpi5 runs the server and
# points IMMICH_MACHINE_LEARNING_URL here (hosts/rpi5/media/immich.nix).
#
# Not services.immich.machine-learning: that module brings the whole server and sets
# PrivateDevices=true, which hides /dev/nvidia*. CUDA comes from onnxruntime, a long
# from-source build (not in cache.nixos.org).
#
# The ML version must equal the server's: both follow `immichVersion` from flake.nix, and the
# assertion below fails the build if they differ.
{
  inputs,
  lib,
  immichVersion,
  ...
}:
let
  mlPort = 3003;

  # Only onnxruntime needs CUDA: it gives the ML worker a CUDAExecutionProvider. A global
  # config.cudaSupport would also compile torch, magma and opencv, which no cache has.
  # Built for this GPU alone (3080 Ti, compute capability 8.6): faster, and 1.32's kernels
  # for newer GPUs don't compile. nvtx, removeReferencesTo and the compiler flag are from
  # NixOS/nixpkgs#608174: drop them once nixpkgs-unstable has it.
  immichMlCuda =
    (import inputs.nixpkgs-unstable {
      system = "x86_64-linux";
      config.allowUnfree = true;
      overlays = [
        (final: prev: {
          onnxruntime =
            (prev.onnxruntime.override {
              cudaSupport = true;
              ncclSupport = false; # multi-GPU only
            }).overrideAttrs
              (old: {
                nativeBuildInputs = old.nativeBuildInputs ++ [ final.removeReferencesTo ];
                buildInputs = old.buildInputs ++ [ final.cudaPackages.nvtx ];
                cmakeFlags = old.cmakeFlags ++ [
                  (lib.cmakeFeature "CMAKE_CUDA_COMPILER" (lib.getExe final.cudaPackages.cuda_nvcc))
                  (lib.cmakeFeature "CMAKE_CUDA_ARCHITECTURES" "86")
                ];
              });
        })
      ];
    }).immich-machine-learning;
in
{
  # Guard the server==ML lock-step. immichVersion (flake.nix) is derived from
  # the same nixpkgs-unstable as this package, so a mismatch means something
  # drifted — fail the build rather than break ML silently at runtime.
  assertions = [
    {
      assertion = immichMlCuda.version == immichVersion;
      message =
        "immich-ml (${immichMlCuda.version}) != shared immichVersion (${immichVersion}); "
        + "Immich requires the ML worker and server to be the same version.";
    }
  ];

  systemd.services.immich-machine-learning = {
    description = "Immich machine learning (CLIP + faces) — CUDA on the RTX 3080 Ti";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];

    environment = {
      # Bind all interfaces — reachable only over tailscale0 (a trusted firewall
      # interface, see shared/tailscale.nix) + localhost; no port is opened for
      # other interfaces. Same posture as ollama. The rpi5 reaches it over the
      # tailnet at ${beastHost}:3003. (The package reads IMMICH_HOST/IMMICH_PORT.)
      IMMICH_HOST = "0.0.0.0";
      IMMICH_PORT = toString mlPort;
      # Model cache (~2-4 GB downloads) persisted via CacheDirectory below.
      MACHINE_LEARNING_CACHE_FOLDER = "/var/cache/immich-ml";
      XDG_CACHE_HOME = "/var/cache/immich-ml";
      # Evict the model from VRAM after 5 min idle. Secondary safety — the
      # gamemode stop hook (configuration.nix) is the primary VRAM-freeing
      # mechanism during gameplay.
      MACHINE_LEARNING_MODEL_TTL = "300";
    };

    serviceConfig = {
      ExecStart = lib.getExe immichMlCuda;
      # Dedicated ephemeral user; the model cache survives restarts because
      # CacheDirectory is managed by systemd (owned by the DynamicUser).
      DynamicUser = true;
      CacheDirectory = "immich-ml"; # → /var/cache/immich-ml
      Restart = "on-failure";
      RestartSec = 5;
      # No PrivateDevices: the worker needs /dev/nvidia*.
    };
  };
}

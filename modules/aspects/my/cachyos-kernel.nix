# CachyOS Kernel Aspect
#
# This aspect enables the CachyOS kernel with optimizations and patches from https://github.com/CachyOS/kernel-patches
# The kernel is provided by https://github.com/xddxdd/nix-cachyos-kernel with pre-built binaries available via cache.
#
# Features:
# - Latest CachyOS kernel with optimizations and performance patches
# - ZFS support via CachyOS-patched ZFS modules (automatically enabled if ZFS is in use)
# - Binary cache support for faster deployments
#
# Usage:
#   Add to your host's includes:
#     (cachyos-kernel { }) # Uses "latest-lto" variant by default
#     (cachyos-kernel { variant = "bore-lto-x86_64-v3"; }) # BORE scheduler, built for x86-64-v3 CPUs (laptops)
#     (cachyos-kernel { variant = "server"; }) # Throughput-tuned server kernel (harmony)
#
# A variant is the suffix of a `linuxPackages-cachyos-<variant>` attribute in the pinned overlay: latest, lts, server,
# bore, eevdf, bmq, rt-bore, hardened, rc or deckify, each optionally -lto, and some also in -x86_64-v2/-v3/-v4 and -zen4
# builds. Not every variant is in the binary cache (server-lto currently isn't), and the -x86_64-*/-zen4 builds have no
# cached ZFS module. Check before switching a host:
#   nix path-info --store https://cache.lantian.pub/lantian \
#     $(nix eval --raw .#nixosConfigurations.<host>.config.boot.kernelPackages.kernel.outPath)
# See https://github.com/xddxdd/nix-cachyos-kernel for details.
#
# Note: This aspect uses mkForce to override any other kernel settings (including the standard boot aspect). If you're
#       using ZFS, this will automatically use the CachyOS-patched ZFS module.
#
# After adding this aspect, run: nix run .#write-flake
#
{ inputs, ... }: {
  flake-file = {
    # Don't follow any sub-inputs since that'll invalidate the cache
    inputs.nix-cachyos-kernel.url = "github:xddxdd/nix-cachyos-kernel/release";

    nixConfig = {
      extra-substituters = [
        "https://cache.lantian.pub/lantian"
        "https://cache.xinux.uz"
      ];

      extra-trusted-public-keys = [
        "lantian:WVGO7vsRMSEN+h7Lp7kv6SAmrkEXgUGbbXm7jMDjBuQ="
        "cache.xinux.uz:BXCrtqejFjWzWEB9YuGB7X2MV4ttBur1N8BkwQRdH+0="
      ];
    };
  };

  my.cachyos-kernel =
    {
      variant ? "latest-lto",
    }:
    {
      nixos =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        {
          boot = {
            # Use mkForce to override the default kernel (including ZFS aspect if present)
            kernelPackages = lib.mkForce pkgs.cachyosKernels."linuxPackages-cachyos-${variant}";
            # Configure ZFS to use the CachyOS-patched module (NixOS will only use this if ZFS is enabled)
            zfs.package = config.boot.kernelPackages.zfs_cachyos;
          };

          nixpkgs.overlays = [
            # Use the exact kernel versions as defined in nix-cachyos-kernel repo.
            # Guarantees binary cache availability.
            inputs.nix-cachyos-kernel.overlays.pinned
          ];
        };
    };
}

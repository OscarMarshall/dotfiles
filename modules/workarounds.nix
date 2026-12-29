# `workarounds.<name>`: config that exists only because something upstream is broken, missing or
# not yet allowed (a pinned package, an override, a patch), declared next to the workaround itself
# with a way to tell that it's no longer needed. Any module file can set one:
#
#   workarounds.nixd-llvm = {
#     body = "Drop the `llvmPackages` override on nixd in modules/aspects/my/emacs/emacs.nix.";
#     obsoleteIfCached = inputs.nixpkgs.legacyPackages.x86_64-linux.nixd;
#   };
#
# Each of the four conditions marks the workaround obsolete when it holds; set at least one:
# - `obsolete`: a boolean (unset means no such condition), decided at evaluation (a version
#   comparison, an option that now exists). `stockNixos` (below) evaluates a bare NixOS system, to
#   see what an upstream module does on its own.
# - `obsoleteIfCached`: a package that cache.nixos.org has, i.e. Hydra built it. Use the unpatched
#   package from `inputs.nixpkgs.legacyPackages`, so its store path is the one Hydra builds. Costs one
#   HTTP request, never a build.
# - `obsoleteIfBuilds`: a derivation that builds only once the workaround isn't needed (a test
#   against the stock package). CI builds it on every push to `main`, so keep it cheap.
# - `obsoleteIfClosed`: upstream issues or PRs, as `github:<owner>/<repo>#<n>` or
#   `gitlab:<host>/<project path>#<n>`, for a runtime bug no build can see; obsolete once every one
#   is closed. Closed isn't released: say in `body` to check the fix has reached the version used.
#
# The Test workflow's `workarounds` job reads the `workarounds` flake output after each push to
# `main` and opens one GitHub issue per obsolete workaround, titled `title`. It skips a title any
# issue (open or closed) already has, so closing an issue acknowledges it for good; put a version in
# the title (as qbittorrent.nix does) to be asked again when that changes. An obsolete workaround
# never fails a build, so a Dependabot bump that makes one obsolete still merges.
{
  config,
  lib,
  inputs,
  ...
}:
{
  options.workarounds = lib.mkOption {
    default = { };
    description = "Workarounds to report as GitHub issues once they're no longer needed.";

    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }: {
          options = {
            body = lib.mkOption {
              description = "The issue's text: what the workaround is, and what to remove or change.";
              type = lib.types.lines;
            };

            obsolete = lib.mkOption {
              default = null;
              type = lib.types.nullOr lib.types.bool;
            };

            obsoleteIfBuilds = lib.mkOption {
              default = null;
              type = lib.types.nullOr lib.types.package;
            };

            obsoleteIfCached = lib.mkOption {
              default = null;
              type = lib.types.nullOr lib.types.package;
            };

            obsoleteIfClosed = lib.mkOption {
              default = [ ];
              type = lib.types.listOf (lib.types.strMatching "(github:[^/#]+/[^/#]+|gitlab:[^/#]+/[^#]+)#[0-9]+");
            };

            title = lib.mkOption {
              default = "Workaround no longer needed: ${name}";
              type = lib.types.str;
            };
          };
        }
      )
    );
  };

  config = {
    # `stockNixos modules` is the `config` of a bare x86_64-linux NixOS system from nixpkgs alone with
    # `modules` added: what an upstream module does with none of this repo's aspects on top, for an
    # `obsolete` check on an option a workaround overrides.
    _module.args.stockNixos =
      modules:
      (inputs.nixpkgs.lib.nixosSystem {
        modules = [
          {
            boot.loader.grub.enable = false;

            fileSystems."/" = {
              device = "none";
              fsType = "tmpfs";
            };

            system.stateVersion = "26.05";
          }
        ]
        ++ modules;

        system = "x86_64-linux";
      }).config;

    # What CI reads: `nix eval --json .#workarounds.report`, then `nix build .#workarounds.builds.<name>`
    # for each name in its `builds`.
    flake.workarounds = {
      builds = lib.filterAttrs (_: drv: drv != null) (lib.mapAttrs (_: w: w.obsoleteIfBuilds) config.workarounds);

      report = lib.mapAttrs (name: w: {
        inherit (w) body title;
        builds = w.obsoleteIfBuilds != null;
        cached = if w.obsoleteIfCached == null then null else w.obsoleteIfCached.outPath;
        closed = w.obsoleteIfClosed;

        obsolete =
          if w.obsolete == null && w.obsoleteIfBuilds == null && w.obsoleteIfCached == null && w.obsoleteIfClosed == [ ] then
            throw "workarounds.${name}: set `obsolete`, `obsoleteIfBuilds`, `obsoleteIfCached` or `obsoleteIfClosed` (modules/workarounds.nix)"
          else
            w.obsolete == true;
      }) config.workarounds;
    };
  };
}

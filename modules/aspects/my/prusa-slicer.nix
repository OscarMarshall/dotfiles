{
  my.prusa-slicer = { user, ... }: {
    homeManager = { pkgs, ... }: {
      home.packages = [
        # nixpkgs' prusa-slicer 2.9.8 stopped compiling with its newer clang; NixOS/nixpkgs#607502
        # fixes it, but hasn't reached nixpkgs-unstable yet. Drop this override once it has.
        (pkgs.prusa-slicer.overrideAttrs (old: {
          patches = old.patches or [ ] ++ [
            (pkgs.fetchpatch {
              hash = "sha256-VUFsA62U/AjKBAIBfnBmo6BP/r8pmilsWBr/JYmQDjQ=";
              url = "https://raw.githubusercontent.com/NixOS/nixpkgs/0e9c4f5f1d61de3900a7fc1ff9ac738ee1ad79d0/pkgs/by-name/pr/prusa-slicer/fix-clang-warnings.patch";
            })
          ];
        }))
      ];
    };

    # Printer / filament / print-setting profiles and app config - see my.orca-slicer for the
    # rationale. `preserve` (modules/aspects/my/preserve.nix) is inert without my.preservation.
    preserve.users.${user.userName}.directories = [ ".config/PrusaSlicer" ];
  };
}

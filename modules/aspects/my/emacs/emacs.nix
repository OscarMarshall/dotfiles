# `checks.clojure-ts-grammar-pin` (below) tracks whether the tree-sitter-clojure pin is still
# needed. It runs Doom's clojure-ts-mode against both the stock nixpkgs grammar and the pinned one:
# the pinned grammar must compile every font-lock rule, and the stock grammar must NOT - once it
# does, nixpkgs has caught up and the check fails, telling you to drop the pin.
#
# Like modules/aspects/my/dns.nix, the check reads host configs through this file's top-level
# `config`; don't add `config` to the perSystem function signature (infinite recursion).
{
  config,
  lib,
  den,
  inputs,
  ...
}:

let
  # clojure-ts-mode's font-lock queries use node types (e.g. `str_content`) that only exist on the
  # grammar revision it pins in `clojure-ts-grammar-recipes`, not on the master branch nixpkgs
  # packages. Without this, opening a Clojure file warns `treesit-font-lock-rules-mismatch`.
  pinClojureGrammar =
    pkgs: grammar:
    grammar.overrideAttrs {
      src = pkgs.fetchFromGitHub {
        hash = "sha256-+Miraf8kI8rZg7SYdfNM+mb78k9xNDUKYg3VTFzUHMo=";
        owner = "sogaiu";
        repo = "tree-sitter-clojure";
        rev = "69070d2e4563f8f58c7f57b0c8e093a08d7a5814"; # branch unstable-20250526
      };

      version = "0-unstable-2025-05-26";
    };
in
{
  flake-file.inputs = {
    nix-doom-emacs-unstraightened = {
      url = "github:marienz/nix-doom-emacs-unstraightened";

      inputs = {
        # Unused: we set `doomDir` explicitly below instead of relying on this
        # input's default. Left unfollowed, it resolves to a mutable relative
        # `path` input inside nix-doom-emacs-unstraightened, which Lix refuses
        # to write into our (immutable, git-committed) flake.lock.
        doomdir.follows = "nixpkgs";
        nixpkgs.follows = "nixpkgs";
      };
    };

    # babashka pinned to the last nixpkgs commit with GraalVM 25.5: GraalVM 25.6's native-image wants a
    # `.symbols` manifest next to every static library, which glibc.static doesn't ship, so babashka
    # fails to build (https://github.com/NixOS/nixpkgs/issues/598697). A bare commit URL keeps
    # `nix flake update` from moving it; `checks.babashka-graalvm-pin` (below) fails once that issue is
    # fixed, telling you to drop this input. No
    # `nixpkgs.follows` on purpose: following would discard the pin.
    nixpkgs-babashka.url = "github:nixos/nixpkgs/478c8314389ef60a6286b825d8ab363ab62f73bd";
  };

  my.emacs = { host, user, ... }: {
    includes = [ (den._.unfree [ "aspell-dict-en-science" ]) ];

    homeManager = { pkgs, ... }: {
      imports = [ (inputs.nix-doom-emacs-unstraightened.homeModule or { }) ];
      home.sessionVariables.EDITOR = "emacs -nw";

      programs.doom-emacs = {
        enable = true;
        doomDir = ./doom;
        # Graphical hosts get the native Wayland build. The default pkgs.emacs is Lucid/X11, so on
        # Wayland it runs through XWayland at 1x and the compositor upscales it to the fractional
        # output scale (1.5x on tensoon), which makes text noticeably soft next to native clients
        # like Ghostty. Trade-off: like any GTK build, the daemon exits when its display goes away
        # (logout, compositor crash) - systemd restarts it, but unsaved buffers are lost (Doom's
        # auto-save files cover most of it). Headless hosts get the terminal-only build: pgtk
        # would pull in GTK3 and WebKitGTK (xwidgets), ~0.7 GB nothing there uses.
        emacs = if host.graphical or false then pkgs.emacs-pgtk else pkgs.emacs-nox;
        experimentalFetchTree = true;

        extraBinPackages = with pkgs; [
          coreutils
          fd
          git
          ripgrep

          (aspellWithDicts (dicts: [ dicts.en ]))
          inputs.nixpkgs-babashka.legacyPackages.${pkgs.stdenv.hostPlatform.system}.babashka
          bash-language-server
          clj-kondo
          cljfmt
          clojure
          clojure-lsp
          cmake
          editorconfig-core-c
          eslint
          gnupg
          metals
          multimarkdown

          lix
          nixd
          nixfmt

          js-beautify
          nodejs
          pinentry-emacs
          prettier
          ruby-lsp
          rubyPackages.solargraph
          scalafmt
          shellcheck
          shfmt
          stylelint
          typescript
          typescript-language-server
          vscode-langservers-extracted
          yaml-language-server
        ];

        extraPackages = epkgs: [
          (epkgs.treesit-grammars.with-grammars (
            grammars:
            builtins.attrValues (grammars // { tree-sitter-clojure = pinClojureGrammar pkgs grammars.tree-sitter-clojure; })
          ))
        ];
      };

      services.emacs.enable = true;
    };

    # nix-doom-emacs-unstraightened keeps DOOMDIR / the Emacs profile in the store. The wrapper
    # still sets DOOMLOCALDIR (~/.local/share/nix-doom), but current Doom ignores it for state and
    # writes per-profile (DOOMPROFILE=nix) under the XDG dirs instead: bookmarks and persp
    # workspaces in doom-data-dir, recentf / savehist / projectile's known projects and the
    # native-comp eln-cache (minutes to rebuild) in doom-cache-dir, plus doom-state-dir. Check with
    # `emacsclient -e '(list doom-data-dir doom-cache-dir doom-state-dir)'`. `preserve`
    # (modules/aspects/my/preserve.nix) is inert without my.preservation.
    preserve.users.${user.userName}.directories = [
      ".cache/doom"
      ".local/share/doom"
      ".local/state/doom"
    ];
  };

  perSystem =
    { pkgs, ... }:
    let
      # The first host/user on this system with Doom Emacs enabled: the check must exercise the
      # exact clojure-ts-mode Doom ships, which can differ from nixpkgs' own `emacsPackages` copy.
      doom = lib.findFirst (x: x != null) null (
        lib.concatMap (
          hostCfg:
          lib.optionals (hostCfg.pkgs.stdenv.hostPlatform.system == pkgs.stdenv.hostPlatform.system) (
            lib.mapAttrsToList (
              _: userCfg:
              if userCfg.programs.doom-emacs.enable or false then
                {
                  inherit (hostCfg) pkgs;
                  emacs = userCfg.programs.doom-emacs.finalEmacsPackage;
                }
              else
                null
            ) (hostCfg.config.home-manager.users or { })
          )
        ) (lib.attrValues config.flake.nixosConfigurations)
      );
      # clojure-ts-mode also uses these two (docstrings, regex literals); include them so it never
      # tries to fetch and compile a missing grammar.
      grammarsWith =
        clojure:
        doom.pkgs.emacsPackages.treesit-grammars.with-grammars (g: [
          clojure
          g.tree-sitter-markdown-inline
          g.tree-sitter-regex
        ]);
      # Exits 0 if every font-lock rule compiles, 1 on a grammar/rules mismatch, 2 otherwise.
      probe = pkgs.writeText "clojure-ts-probe.el" ''
        ;;; -*- lexical-binding: t -*-
        (require 'treesit)
        (setq treesit-extra-load-path (list (getenv "GRAMMARS"))
              clojure-ts-ensure-grammars nil)
        (unless (treesit-language-available-p 'clojure)
          (message "tree-sitter-clojure grammar not found")
          (kill-emacs 2))
        (require 'clojure-ts-mode)
        (kill-emacs
         (condition-case err
             (with-temp-buffer
               (insert "(ns foo)\n(defn bar \"doc\" [x] x)\n")
               (clojure-ts-mode)
               (font-lock-ensure)
               (if (and (get-buffer "*Warnings*")
                        (with-current-buffer "*Warnings*"
                          (string-match-p "treesit-font-lock-rules-mismatch" (buffer-string))))
                   1
                 0))
           (treesit-query-error (message "%S" err) 1)
           (error (message "%S" err) 2)))
      '';
      stockGrammar = doom.pkgs.tree-sitter-grammars.tree-sitter-clojure;
    in
    {
      checks = {
        # Tracks whether the nixpkgs-babashka pin is still needed: builds stock nixpkgs' babashka and
        # passes only while that fails with the GraalVM 25.6 symbol-manifest error. Once stock babashka
        # builds, the check fails, telling you to drop the pin. The broken build fails within seconds.
        babashka-graalvm-pin = pkgs.babashka-unwrapped.overrideAttrs (old: {
          # Not `( ... ) || status=$?`: bash ignores `set -e` inside a tested subshell, so a failed
          # native-image would fall through to postBuild and look like success.
          buildPhase = ''
            set +e
            (
              set -e
              ${old.buildPhase}
            ) > build.log 2>&1
            status=$?
            set -e

            if [ "$status" -eq 0 ]; then
              echo "Stock nixpkgs babashka now builds (NixOS/nixpkgs#598697 is fixed)." >&2
              echo "Drop the nixpkgs-babashka input and this check from modules/aspects/my/emacs/emacs.nix," >&2
              echo "use pkgs.babashka again, then run 'nix run .#write-flake && nix flake lock'." >&2
              exit 1
            fi
            if ! grep -q 'Missing static library symbol manifest' build.log; then
              tail -n 50 build.log >&2
              echo "Stock babashka failed to build, but not with the known GraalVM symbol-manifest error;" >&2
              echo "see the log above. The nixpkgs-babashka pin may need revisiting." >&2
              exit 1
            fi
          '';

          doInstallCheck = false;
          dontFixup = true;
          installPhase = "touch $out";
          pname = "babashka-graalvm-pin-check";
          postInstall = "";
        });

        # Always defined (only its value depends on `doom`): making the attribute itself conditional
        # forces host evaluation while flake-parts is still merging modules -> infinite recursion.
        clojure-ts-grammar-pin =
          if doom == null then
            pkgs.runCommand "clojure-ts-grammar-pin-check" { } "touch $out"
          else
            pkgs.runCommand "clojure-ts-grammar-pin-check" { } ''
              export HOME=$TMPDIR
              probe() {
                status=0
                GRAMMARS=$1 ${doom.emacs}/bin/emacs -Q --batch -l ${probe} || status=$?
              }

              probe ${grammarsWith (pinClojureGrammar doom.pkgs stockGrammar)}/lib
              if [ "$status" -ne 0 ]; then
                echo "clojure-ts-mode's font-lock rules don't compile against the pinned grammar set (exit $status);" >&2
                echo "see the warning above for which grammar. If it's tree-sitter-clojure, move the pin in" >&2
                echo "modules/aspects/my/emacs/emacs.nix to the revision clojure-ts-mode lists in clojure-ts-grammar-recipes." >&2
                exit 1
              fi

              probe ${grammarsWith stockGrammar}/lib
              case "$status" in
                1) ;; # stock grammar still mismatches, so the pin is still needed
                0)
                  echo "nixpkgs' stock tree-sitter-clojure (${stockGrammar.version}) now matches clojure-ts-mode." >&2
                  echo "Remove the pin (pinClojureGrammar) in modules/aspects/my/emacs/emacs.nix." >&2
                  exit 1
                  ;;
                *)
                  echo "Probing the stock tree-sitter-clojure failed unexpectedly (exit $status)." >&2
                  exit 1
                  ;;
              esac

              touch $out
            '';
      };
    };
}

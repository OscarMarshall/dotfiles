{
  lib,
  den,
  inputs,
  my,
  ...
}:
{
  flake-file.inputs = {
    claude-code-nix = {
      url = "github:sadjow/claude-code-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    ponytail = {
      url = "github:DietrichGebert/ponytail";
      flake = false;
    };
  };

  my.claude = { host, user, ... }: {
    includes = [
      (den._.unfree [ "claude-code" ])
      my.mcp-servers
      my.proton-pass
    ];

    homeManager =
      { config, pkgs, ... }:
      let
        # Secrets reach Claude only through a Proton Pass agent access token
        # (https://proton.me/blog/pass-access-tokens): read-only, limited to the items granted to
        # the agent, and every read is logged in Pass together with the reason the agent gives.
        # Claude never uses the user's own pass-cli session, agenix, or a $GH_TOKEN inherited from
        # fish.
        #
        # The token is never in the repo or the Nix store. `claude-pass-setup` (run once, and again
        # to renew it) creates or renews the agent with the user's session, grants it exactly the
        # items in `startupSecrets`, and writes the token to `tokenFile`. From then on, everything
        # goes through `claude-pass`, so any Claude frontend that can run commands uses the same path
        # (the Claude desktop app included, which never runs the `claude` wrapper).
        agentName = "claude-code";
        # pass-cli as the agent: its own session in $XDG_RUNTIME_DIR (tmpfs, cleared at logout), never
        # the user's ~/.local/share/proton-pass-cli. `fs` keeps the session's DB key next to it, not in
        # the user's keyring. The token is only handed to `login` (under a lock, so concurrent
        # launches don't log in over each other); other commands, like the program `run` starts,
        # never see it.
        claudePass = pkgs.writeShellScriptBin "claude-pass" ''
          set -eu
          dir="''${XDG_RUNTIME_DIR:-/run/user/$UID}/claude-proton-pass"
          mkdir -p -m 700 "$dir"
          export PROTON_PASS_SESSION_DIR="$dir" PROTON_PASS_KEY_PROVIDER=fs
          unset PROTON_PASS_LINUX_KEYRING PROTON_PASS_PERSONAL_ACCESS_TOKEN
          if [ "''${1:-}" = login ]; then
            if [ ! -s ${lib.escapeShellArg tokenFile} ]; then
              echo "claude-pass: no agent token at ${tokenFile}. Ask the user to run claude-pass-setup." >&2
              exit 1
            fi
            PROTON_PASS_PERSONAL_ACCESS_TOKEN="$(<${lib.escapeShellArg tokenFile})"
            export PROTON_PASS_PERSONAL_ACCESS_TOKEN
            exec ${flock} "$dir.lock" ${passCli} "$@"
          fi
          exec ${passCli} "$@"
        '';
        claudePassSetup = pkgs.writeShellScriptBin "claude-pass-setup" ''
          set -euo pipefail

          usage() {
            cat <<'EOF'
          Usage: claude-pass-setup [--expiration 1h|1d|1w|1m|3m|6m|1y] [--paste]

          Installs the Proton Pass agent access token Claude Code reads its secrets with, at
          ${tokenFile}.

          By default, creates the "${agentName}" agent with your own pass-cli session (or renews it,
          which stops the old token working) and grants it read access to:
          ${lib.concatMapStrings (item: "  Personal / ${item}\n") secretItems}
          --paste        Prompt for a token made elsewhere (pass.proton.me > Settings > Access tokens)
                         instead. Grant it the items above yourself.
          --expiration   How long the token lasts (default 1y). Rerun this script to renew it.
          EOF
          }

          expiration=1y
          paste=
          while [ $# -gt 0 ]; do
            case "$1" in
              --paste) paste=1 ;;
              --expiration)
                expiration="''${2:?--expiration needs a value}"
                shift
                ;;
              -h | --help)
                usage
                exit 0
                ;;
              *)
                usage >&2
                exit 2
                ;;
            esac
            shift
          done

          # Your own session, with my.proton-pass's keyring provider, never Claude's.
          user_pass() {
            env -u PROTON_PASS_SESSION_DIR -u PROTON_PASS_KEY_PROVIDER -u PROTON_PASS_PERSONAL_ACCESS_TOKEN \
              PROTON_PASS_LINUX_KEYRING=${config.home.sessionVariables.PROTON_PASS_LINUX_KEYRING} ${passCli} "$@"
          }

          if [ -n "$paste" ]; then
            read -rsp 'Agent access token (pst_...): ' token </dev/tty
            echo
          else
            if ! user_pass info >/dev/null 2>&1; then
              echo "Log in to Proton Pass first (pass-cli login), then rerun this." >&2
              exit 1
            fi
            if out="$(user_pass agent create ${agentName} --expiration "$expiration" 2>&1)"; then
              echo "Created the ${agentName} agent."
            elif out="$(user_pass agent renew ${agentName} --expiration "$expiration" 2>&1)"; then
              echo "Renewed the ${agentName} agent. Its old token no longer works."
            else
              echo "Couldn't create or renew the ${agentName} agent:" >&2
              echo "$out" >&2
              exit 1
            fi
            token="$(grep -m1 -oE 'pst_[^[:space:]"]+' <<<"$out" || :)"
            if [ -z "$token" ]; then
              echo "Couldn't find the token in pass-cli's output. Create one in the web app and rerun with --paste." >&2
              exit 1
            fi
            for item in ${lib.escapeShellArgs secretItems}; do
              user_pass agent access grant ${agentName} --vault-name Personal --item-title "$item" >/dev/null 2>&1 ||
                echo "Note: granting \"$item\" failed (already granted, or the item is missing)." >&2
            done
          fi

          case "$token" in
            pst_*) ;;
            *)
              echo "That doesn't look like an access token (pst_...)." >&2
              exit 1
              ;;
          esac

          # Check it logs in, in a throwaway session.
          tmp="$(mktemp -d)"
          trap 'rm -rf "$tmp"' EXIT
          if ! PROTON_PASS_SESSION_DIR="$tmp" PROTON_PASS_KEY_PROVIDER=fs PROTON_PASS_PERSONAL_ACCESS_TOKEN="$token" \
            ${passCli} login >/dev/null 2>&1; then
            echo "The token didn't log in to Proton Pass." >&2
            exit 1
          fi
          PROTON_PASS_SESSION_DIR="$tmp" PROTON_PASS_KEY_PROVIDER=fs ${passCli} logout >/dev/null 2>&1 || :

          install -d -m 700 ${lib.escapeShellArg (dirOf tokenFile)}
          (umask 077 && printf '%s\n' "$token" >${lib.escapeShellArg "${tokenFile}.tmp"})
          mv ${lib.escapeShellArg "${tokenFile}.tmp"} ${lib.escapeShellArg tokenFile}
          # Drop Claude's current session so the next lookup logs in with the new token.
          rm -rf "''${XDG_RUNTIME_DIR:-/run/user/$UID}/claude-proton-pass"
          echo "Saved the token to ${tokenFile}. New Claude sessions will use it."
        '';
        flock = lib.getExe' pkgs.util-linux "flock";
        passCli = lib.getExe' pkgs.proton-pass-cli "pass-cli";
        # Sourced by the `claude` wrapper, which runs under `bash -e`: the function is called with
        # `|| :`, so a failure (no token, token revoked, offline) leaves the secrets unset and never
        # stops Claude from starting. One `inject` is one Proton sync (~5s); a separate `item view`
        # per secret took ~8s each. It logs in only when the `inject` fails (no session yet, or it
        # expired).
        passEnv = pkgs.writeText "claude-proton-pass-env.sh" ''
          unset ${lib.concatStringsSep " " secretNames} GH_TOKEN

          __claude_proton_pass_inject() {
            PROTON_PASS_AGENT_REASON='Claude Code startup: export GitHub and Beszel credentials' \
              ${lib.getExe claudePass} inject -i ${
                pkgs.writeText "claude-secrets.tmpl" (
                  lib.concatMapStrings (
                    name: "{{ pass://Personal/${startupSecrets.${name}.item}/${startupSecrets.${name}.field} }}\n"
                  ) secretNames
                )
              } 2>/dev/null
          }
          __claude_proton_pass() {
            local secrets
            secrets="$(__claude_proton_pass_inject)" || {
              ${lib.getExe claudePass} login >/dev/null 2>&1 && secrets="$(__claude_proton_pass_inject)"
            } || return
            { ${lib.concatMapStrings (name: "read -r ${name}; ") secretNames}} <<<"$secrets" || :
            # `gh` uses the GitHub MCP server's token.
            GH_TOKEN="$GITHUB_PERSONAL_ACCESS_TOKEN"
            export ${lib.concatStringsSep " " secretNames} GH_TOKEN
          }
          __claude_proton_pass || :
          unset -f __claude_proton_pass __claude_proton_pass_inject
        '';
        secretItems = lib.unique (lib.mapAttrsToList (_: s: s.item) startupSecrets);
        # attrNames is sorted, so the `inject` template and the `read`s below stay in the same order.
        secretNames = lib.attrNames startupSecrets;
        # Exported by the `claude` wrapper at startup: env var -> Personal vault item and field. The
        # Beszel items are hand-made copies of beszel.nix's generated secrets. If agenix regenerates
        # those, update Proton Pass to match.
        startupSecrets = {
          BESZEL_API_KEY = {
            field = "password";
            item = "Beszel API";
          };

          BESZEL_PASSWORD = {
            field = "password";
            item = "Beszel";
          };

          GITHUB_PERSONAL_ACCESS_TOKEN = {
            field = "API Key";
            item = "GitHub MCP Server";
          };
        };
        tokenFile = "${config.xdg.configHome}/claude-proton-pass/token";
        # Headless hosts (harmony) have no Secret Service, so the user's pass-cli session (which
        # `claude-pass-setup` needs) has nowhere to keep its DB key. Claude there gets no secrets and
        # no GitHub MCP server.
        useProtonPass = host.graphical or false;
      in
      {
        home.packages =
          with pkgs;
          [
            gh
            jq
            nodejs
            python3
            uv
          ]
          ++ lib.optionals useProtonPass [
            claudePass
            claudePassSetup
          ];

        programs.claude-code = {
          enable = true;

          # Wraps the real binary (rather than using `settings.env`, which has no secret-file
          # indirection - `programs.claude-code.settings` is plain freeform JSON, so any value there
          # is baked into the Nix store in plaintext) to give every Claude Code session, including
          # its own Bash tool calls, credentials for the beszel-api vhost (nginx.nix's
          # `basicAuthSecret`) without an interactive Authentik login. Unlike Netdata (no auth of
          # its own), Beszel's hub needs a real login on top of that vhost's Basic Auth gate -
          # $BESZEL_API_KEY is the Basic Auth password, $BESZEL_PASSWORD is the actual hub
          # account's password (same name leo-lem/terraform-provider-beszel itself reads - see
          # that secret's own comment in beszel.nix) - email is the fixed, non-secret
          # `admin@beszel.local` from beszel.nix, safe to hardcode since it's never a real mailbox.
          #
          # All of them are read through the Proton Pass agent token (see `passEnv` above), including
          # $GITHUB_PERSONAL_ACCESS_TOKEN, which the GitHub MCP server inherits, and $GH_TOKEN for
          # `gh`. Doing it in the wrapper also covers sessions that never see fish's environment
          # (`claude bg-spare` daemon spares, the Bash tool).
          #
          # A plain `writeShellScriptBin "claude" ...` wrapper has no version metadata, and the
          # module uses `lib.getVersion cfg.package` to pick between its modern and "legacy"
          # `--plugin-dir` MCP/plugin wrapper strategies - losing that made it silently fall back to
          # the legacy one (surfaced as a build warning: "Strict-parser subcommands such as `claude
          # rc` may reject managed MCP, LSP, or plugin arguments"). `symlinkJoin` + `makeWrapper`
          # instead, with `version` re-attached explicitly, keeps the underlying package's version
          # visible to that check.
          package =
            let
              unwrapped = inputs.claude-code-nix.packages.${pkgs.stdenv.hostPlatform.system}.claude-code;
            in
            pkgs.symlinkJoin {
              name = "claude-${unwrapped.version}";
              nativeBuildInputs = [ pkgs.makeWrapper ];
              paths = [ unwrapped ];

              postBuild = ''
                wrapProgram $out/bin/claude ${
                  lib.optionalString useProtonPass (
                    lib.escapeShellArgs [
                      "--run"
                      "source ${passEnv}"
                    ]
                  )
                }
              '';
            }
            // {
              inherit (unwrapped) version;
            };

          # Global CLAUDE.md: tells every session how secrets reach it.
          context = lib.mkIf useProtonPass ''
            # Secrets

            Secrets reach you only through Proton Pass, using your own agent access token via
            `claude-pass` (pass-cli with your own agent session). Never use plain `pass-cli`, which is
            the user's own session. Never read agenix secret files, `~/.local/share/proton-pass-cli`,
            the user's keyring, or the token file itself, and never ask for a secret to be pasted into
            the chat.

            - `$GH_TOKEN`, `$GITHUB_PERSONAL_ACCESS_TOKEN`, `$BESZEL_API_KEY` and `$BESZEL_PASSWORD` are
              set at startup when you're launched through the `claude` command. If they're unset (for
              example in the Claude desktop app), fetch what you need with `claude-pass`, below:
              `${
                lib.concatMapStringsSep ", " (
                  name: "${name}=pass://Personal/${startupSecrets.${name}.item}/${startupSecrets.${name}.field}"
                ) secretNames
              }` (`GH_TOKEN` is the same value as `GITHUB_PERSONAL_ACCESS_TOKEN`).
            - For any secret, pass a `pass://<vault>/<item>/<field>` reference and give a short, specific
              reason. The reason is logged in Pass:
              - `PROTON_PASS_AGENT_REASON='<why>' FOO='pass://Vault/Item/field' claude-pass run -- <command>`
                (preferred, because it masks the value in output)
              - `PROTON_PASS_AGENT_REASON='<why>' claude-pass item view 'pass://Vault/Item/field'`
            - If it says there's no session or the session expired (agent sessions last 2 hours), run
              `claude-pass login`, then retry.
            - If `claude-pass login` says there's no token, or an item isn't accessible, stop and ask the
              user to run `claude-pass-setup` (which also grants the agent its items), or to grant the
              item to the `${agentName}` agent in Proton Pass. Don't look for the secret anywhere else.
          '';

          enableMcpIntegration = true;

          # Claude-specific MCP servers (as opposed to `my.mcp-servers`, which
          # holds servers shared with other MCP-integrated programs like OpenCode).
          mcpServers = {
            # Inherits the token the `claude` wrapper read through the agent token. No lookup of its
            # own: that would have to use the user's session.
            github = lib.mkIf useProtonPass {
              args = [ "stdio" ];
              command = lib.getExe pkgs.github-mcp-server;
            };

            nixos.command = "${pkgs.mcp-nixos}/bin/mcp-nixos";
          };

          plugins.ponytail = inputs.ponytail;

          settings = {
            agentPushNotifEnabled = true;
            autoUpdaterStatus = "disabled";
            enableWorkflows = true;
            inputNeededNotifEnabled = true;

            permissions.allow = [
              "Bash(git:*)"
              "Bash(nix:*)"
            ];

            statusLine = {
              command = "${pkgs.writeShellScript "claude-code-status-line" ''
                input=$(cat)

                # Single jq call (rather than one per field): cheaper on a path that re-renders on every
                # turn, and a parse failure (silenced below) or a null/missing field then leaves every
                # field empty instead of e.g. $cwd becoming the literal string "null". $binding is
                # whichever of the 5h/7d rate limits is more used, since that is the one that actually
                # constrains the user next - Anthropic's rate-limit headers only ever report a blended
                # utilization percentage (there's no per-window token quota to weigh this by instead).
                # $remaining is floored (not rounded) so the threshold below never overstates it.
                parsed=$(printf '%s' "$input" | ${pkgs.jq}/bin/jq -r '
                  (.workspace.current_dir // "") as $cwd
                  | ([.rate_limits.five_hour, .rate_limits.seven_day] | map(select(.used_percentage != null))) as $windows
                  | (if ($windows | length) > 0 then ($windows | max_by(.used_percentage)) else null end) as $binding
                  | (if $binding then (100 - $binding.used_percentage | floor | tostring) else "" end) as $remaining
                  | (if $binding then ($binding.resets_at // "" | tostring) else "" end) as $resets_at
                  | [$cwd, $remaining, $resets_at]
                  | @tsv
                ' 2>/dev/null)
                IFS=$'\t' read -r cwd remaining resets_at <<<"$parsed"

                branch=""
                worktree_path=""
                if [ -n "$cwd" ] && [ -d "$cwd" ]; then
                  # One rev-parse call for both: --abbrev-ref HEAD prints the literal "HEAD" (not
                  # empty) when detached, unlike `git branch --show-current`, so that case is
                  # normalized back to empty below. A linked worktree's --git-dir sits under
                  # --git-common-dir's ".git/worktrees/", so they differ there but match in the
                  # primary checkout - only then is the toplevel worth showing, since the primary
                  # checkout's location is already implied by the branch alone. --path-format=absolute
                  # is required for that comparison to hold: --git-dir and --git-common-dir are each
                  # printed relative to $cwd by default, and not always at the same relative depth
                  # (e.g. from a subdirectory of the primary checkout, --git-dir alone can come back
                  # absolute), so an unqualified comparison can see them as different even at the
                  # primary checkout.
                  git_info=$(${pkgs.git}/bin/git --no-optional-locks -C "$cwd" rev-parse --path-format=absolute \
                    --abbrev-ref HEAD --show-toplevel --git-dir --git-common-dir 2>/dev/null)
                  if [ -n "$git_info" ]; then
                    # `read var1 var2 ...` stops at the first newline (it's the line terminator, not
                    # just another IFS char), so a plain multi-var read here would leave everything
                    # past $info[0] empty regardless of IFS. An empty -d delimiter makes it read the
                    # whole (NUL-free) output as one record instead, so IFS=$'\n' can split all 4
                    # lines into the array - but since $git_info never contains a NUL, that delimiter
                    # is never found, so `read` always hits EOF and returns non-zero even though the
                    # array came through fine; the `||:` ignores that expected failure explicitly
                    # rather than leaving a bare non-zero status for a future `set -e` to trip on.
                    IFS=$'\n' read -r -d "" -a info <<<"$git_info" || :
                    branch=''${info[0]}
                    [ "$branch" = "HEAD" ] && branch=""
                    if [ -n "''${info[2]}" ] && [ "''${info[2]}" != "''${info[3]}" ]; then
                      worktree_path=''${info[1]/#"$HOME"/\~}
                    fi
                  fi
                fi

                dim='\033[2m'
                branch_color='\033[36m'
                worktree_color='\033[35m'
                reset='\033[0m'

                out=""

                if [ -n "$branch" ]; then
                  out="''${dim}''${branch_color} ''${branch}''${reset}"
                fi

                if [ -n "$worktree_path" ]; then
                  if [ -n "$out" ]; then
                    out="''${out} ''${dim}·''${reset} "
                  fi
                  out="''${out}''${dim}''${worktree_color} ''${worktree_path}''${reset}"
                fi

                if [ -n "$remaining" ]; then
                  limit_color='\033[32m'
                  [ "$remaining" -lt 50 ] && limit_color='\033[33m'
                  [ "$remaining" -lt 20 ] && limit_color='\033[31m'

                  if [ -n "$out" ]; then
                    out="''${out} ''${dim}·''${reset} "
                  fi
                  out="''${out}''${dim}''${limit_color}''${remaining}% left''${reset}"

                  # Only worth surfacing once the binding window is more than half used - above that,
                  # a reset time is just noise next to the percentage.
                  if [ "$remaining" -lt 50 ] && [ -n "$resets_at" ]; then
                    seconds_left=$(( resets_at - $(${pkgs.coreutils}/bin/date +%s) ))
                    if [ "$seconds_left" -gt 0 ]; then
                      days=$(( seconds_left / 86400 ))
                      hours=$(( seconds_left % 86400 / 3600 ))
                      minutes=$(( seconds_left % 3600 / 60 ))
                      if [ "$days" -gt 0 ]; then
                        resets_in="''${days}d ''${hours}h"
                      elif [ "$hours" -gt 0 ]; then
                        resets_in="''${hours}h ''${minutes}m"
                      else
                        resets_in="''${minutes}m"
                      fi
                      out="''${out} ''${dim}(resets in ''${resets_in})''${reset}"
                    fi
                  fi
                fi

                printf '%b' "$out"
              ''}";

              type = "command";
            };
          };
        };
      };

    # Claude Code's state, for ephemeral-root hosts. `preserve` (modules/aspects/my/preserve.nix) is
    # inert without my.preservation. ~/.claude.json is bind-mounted, not symlinked with
    # configureParent: preservation already creates /persist/home/<user> via its home-dir rule, and a
    # configureParent rule for the same path collides with that rule's mode (homeMode "700" vs
    # parent default "0755").
    preserve.users.${user.userName} = {
      directories = [
        ".claude" # project memory, history, todos
        ".config/claude-proton-pass" # claude-pass-setup's agent token
      ];

      files = [ ".claude.json" ]; # auth + config
    };
  };
}

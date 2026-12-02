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
        passCli = lib.getExe' pkgs.proton-pass-cli "pass-cli";
        # Secrets reach Claude Code only through a Proton Pass agent access token
        # (https://proton.me/blog/pass-access-tokens): read-only, limited to the items granted to
        # the agent, and every read is logged in Pass together with the reason the agent gives.
        # Claude never uses the user's own pass-cli session, agenix, or a $GH_TOKEN inherited from
        # fish.
        #
        # The token itself is the one bootstrap credential. It's read once with the user's own
        # session and cached on tmpfs (cleared at logout). After that, everything goes through a
        # separate agent session in the same directory, which every Claude process shares.
        # `PROTON_PASS_KEY_PROVIDER=fs` keeps that session's DB key next to it, not in the user's
        # keyring.
        #
        # The Beszel items are hand-made copies of beszel.nix's generated secrets. If agenix
        # regenerates those, update Proton Pass to match.
        passEnv = pkgs.writeText "claude-proton-pass-env.sh" ''
          # Sourced by the `claude` wrapper, which runs under `bash -e`: the function is called with
          # `|| :`, so a failure (logged out, locked, token revoked) leaves the secrets unset and
          # never stops Claude from starting.
          unset BESZEL_API_KEY BESZEL_PASSWORD GITHUB_PERSONAL_ACCESS_TOKEN GH_TOKEN

          __claude_proton_pass() {
            local dir="''${XDG_RUNTIME_DIR:-/run/user/$UID}/claude-proton-pass" secrets
            mkdir -p -m 700 "$dir/session" || return

            if [ -z "''${PROTON_PASS_PERSONAL_ACCESS_TOKEN:-}" ]; then
              if [ ! -s "$dir/token" ]; then
                # The user's session, with my.proton-pass's keyring provider repeated inline (like
                # halloy.nix): Claude isn't always started from a shell, and without
                # home.sessionVariables pass-cli looks for its DB key in the wrong store.
                (
                  umask 077
                  env -u PROTON_PASS_SESSION_DIR -u PROTON_PASS_KEY_PROVIDER \
                    PROTON_PASS_LINUX_KEYRING=${config.home.sessionVariables.PROTON_PASS_LINUX_KEYRING} \
                    ${passCli} item view 'pass://Personal/Claude Code agent token/API Key' >"$dir/token.tmp" 2>/dev/null &&
                    [ -s "$dir/token.tmp" ] && mv "$dir/token.tmp" "$dir/token"
                ) || { rm -f "$dir/token.tmp"; return 1; }
              fi
              PROTON_PASS_PERSONAL_ACCESS_TOKEN="$(<"$dir/token")"
            fi

            # Exported so Claude can run `pass-cli login` itself when the 2-hour agent session expires.
            export PROTON_PASS_PERSONAL_ACCESS_TOKEN PROTON_PASS_SESSION_DIR="$dir/session" PROTON_PASS_KEY_PROVIDER=fs

            # One `inject` is one Proton sync (~5s); a separate `item view` per secret took ~8s each.
            # Log in only when it fails (no session yet, or expired), under a lock so concurrent
            # launches don't log in over each other. If login fails too, the cached token is
            # probably stale (renewed or revoked), so drop it and read it again next launch.
            __claude_proton_pass_inject() {
              PROTON_PASS_AGENT_REASON='Claude Code startup: export GitHub and Beszel credentials' \
                ${passCli} inject -i ${pkgs.writeText "claude-secrets.tmpl" ''
                  {{ pass://Personal/Beszel API/password }}
                  {{ pass://Personal/Beszel/password }}
                  {{ pass://Personal/GitHub MCP Server/API Key }}
                ''} 2>/dev/null
            }
            secrets="$(__claude_proton_pass_inject)" || {
              ${lib.getExe' pkgs.util-linux "flock"} "$dir/lock" ${passCli} login >/dev/null 2>&1 || {
                rm -f "$dir/token"
                return 1
              }
              secrets="$(__claude_proton_pass_inject)"
            } || return

            { read -r BESZEL_API_KEY; read -r BESZEL_PASSWORD; read -r GITHUB_PERSONAL_ACCESS_TOKEN; } <<<"$secrets" || :
            # `gh` uses the GitHub MCP server's token.
            GH_TOKEN="$GITHUB_PERSONAL_ACCESS_TOKEN"
            export BESZEL_API_KEY BESZEL_PASSWORD GITHUB_PERSONAL_ACCESS_TOKEN GH_TOKEN
          }
          __claude_proton_pass || :
          unset -f __claude_proton_pass __claude_proton_pass_inject
        '';
        # Headless hosts (harmony) have no Secret Service, so the user's pass-cli session has nowhere
        # to keep its DB key (my.proton-pass's `dbus` provider) and the agent token below can't be
        # read. Claude there gets no secrets and no GitHub MCP server.
        useProtonPass = host.graphical or false;
      in
      {
        home.packages = with pkgs; [
          gh
          jq
          nodejs
          python3
          uv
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

            Secrets reach you only through Proton Pass, using your own agent access token. Never read
            agenix secret files, `~/.local/share/proton-pass-cli`, or the user's keyring. Never use the
            user's own pass-cli session (don't unset or override `PROTON_PASS_SESSION_DIR` or
            `PROTON_PASS_KEY_PROVIDER`), and never ask for a secret to be pasted into the chat.

            - `$GH_TOKEN`, `$GITHUB_PERSONAL_ACCESS_TOKEN`, `$BESZEL_API_KEY` and `$BESZEL_PASSWORD` are
              already set at startup when available.
            - For any other secret, pass a `pass://<vault>/<item>/<field>` reference and give a short,
              specific reason. The reason is logged in Pass:
              - `PROTON_PASS_AGENT_REASON='<why>' FOO='pass://Vault/Item/field' pass-cli run -- <command>`
                (preferred, because it masks the value in output)
              - `PROTON_PASS_AGENT_REASON='<why>' pass-cli item view 'pass://Vault/Item/field'`
            - If pass-cli says there's no session or the session expired (agent sessions last 2 hours),
              run `pass-cli login`. It reads `$PROTON_PASS_PERSONAL_ACCESS_TOKEN`.
            - If `$PROTON_PASS_PERSONAL_ACCESS_TOKEN` is unset, or an item isn't accessible, stop and ask
              the user to fix it (for example by granting the item to the agent in Proton Pass). Don't
              look for the secret anywhere else.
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
      directories = [ ".claude" ]; # project memory, history, todos
      files = [ ".claude.json" ]; # auth + config
    };
  };
}

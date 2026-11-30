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

  my.claude = { user, ... }: {
    includes = [
      (den._.unfree [
        "claude-code"
        "proton-pass-cli"
      ])
      my.mcp-servers
    ];

    homeManager =
      { config, pkgs, ... }:
      let
        # Secrets reach Claude Code only through a Proton Pass agent access token
        # (https://proton.me/blog/pass-access-tokens): read-only, limited to the items granted to
        # the agent, and every read is logged in Pass together with the reason the agent gives.
        # Nothing comes from agenix, the user's own pass-cli session, or the environment Claude
        # was started from.
        #
        # The token itself is the one bootstrap credential. It's stored in the user's own vault
        # and read with the user's full pass-cli session (like fish.nix's GH_TOKEN lookup), so
        # it's renewed in Pass with no agenix or YubiKey steps. After that read, everything uses
        # a separate pass-cli session that can see only what the agent was granted.
        agentToken = {
          field = "API Key";
          item = "Claude Code agent token";
          vault = "Personal";
        };
        pass-cli = lib.getExe' pkgs.proton-pass-cli "pass-cli";
        # Sourced by the `claude` wrapper below, so every session (including `claude bg-spare`
        # daemon spares, which never see fish's environment) and its Bash tool and MCP servers
        # get the same environment. Every failure is swallowed: a locked or logged-out Pass leaves
        # Claude without secrets but never stops it from starting.
        passEnv = pkgs.writeText "claude-proton-pass-env.sh" ''
          # Drop anything inherited (e.g. fish's GH_TOKEN), so Pass is the only source.
          unset ${lib.concatStringsSep " " (lib.attrNames startupSecrets)}

          # The token is read with the user's own session, so the user's settings apply:
          # PROTON_PASS_LINUX_KEYRING repeated from my.proton-pass (non-shell launches never see
          # home.sessionVariables), and any Claude-only overrides cleared.
          if [ -z "''${PROTON_PASS_PERSONAL_ACCESS_TOKEN:-}" ]; then
            PROTON_PASS_PERSONAL_ACCESS_TOKEN="$(
              env -u PROTON_PASS_SESSION_DIR -u PROTON_PASS_KEY_PROVIDER \
                PROTON_PASS_LINUX_KEYRING=${
                  lib.escapeShellArg (config.home.sessionVariables.PROTON_PASS_LINUX_KEYRING or "kernel")
                } \
                ${pass-cli} item view --vault-name ${lib.escapeShellArg agentToken.vault} \
                  --item-title ${lib.escapeShellArg agentToken.item} --field ${lib.escapeShellArg agentToken.field} \
                  --output human 2>/dev/null
            )" || PROTON_PASS_PERSONAL_ACCESS_TOKEN=""
          fi

          if [ -n "$PROTON_PASS_PERSONAL_ACCESS_TOKEN" ]; then
            # Exported so Claude can run `pass-cli login` itself when the 2-hour token session
            # expires mid-conversation.
            export PROTON_PASS_PERSONAL_ACCESS_TOKEN
            # A separate session per Claude process, so this session never touches the user's
            # ~/.local/share/proton-pass-cli and concurrent sessions can't log each other out.
            # `fs` keeps the session's DB key with the session rather than in the user's
            # keyring. The directory is on tmpfs (cleared at logout) with mode 0700.
            PROTON_PASS_SESSION_DIR="$(mktemp -d "''${XDG_RUNTIME_DIR:-/tmp}/claude-proton-pass.XXXXXX")" &&
              export PROTON_PASS_SESSION_DIR PROTON_PASS_KEY_PROVIDER=fs &&
              ${pass-cli} login >/dev/null 2>&1 &&
              {
                ${lib.concatStrings (
                  lib.mapAttrsToList (name: ref: ''
                    ${name}="$(PROTON_PASS_AGENT_REASON=${lib.escapeShellArg "Claude Code startup: export \$${name}"} ${pass-cli} item view ${lib.escapeShellArg ref} --output human 2>/dev/null)" &&
                      [ -n "''$${name}" ] && export ${name} || unset ${name}
                  '') startupSecrets
                )}
              }
          else
            unset PROTON_PASS_PERSONAL_ACCESS_TOKEN
          fi
          :
        '';
        # Resolved at startup through the agent session. The agent needs a viewer grant on each
        # item (`pass-cli agent access grant <agent> --vault-name Personal --item-title <item>`).
        startupSecrets = {
          # $BESZEL_API_KEY is the beszel-api vhost's Basic Auth password (nginx.nix's
          # `basicAuthSecret`); $BESZEL_PASSWORD is the hub account's own password (the same
          # name leo-lem/terraform-provider-beszel reads; see beszel.nix). Copies of beszel.nix's
          # generated secrets. The email is the fixed, non-secret `admin@beszel.local`.
          BESZEL_API_KEY = "pass://Personal/Beszel/API Key";
          BESZEL_PASSWORD = "pass://Personal/Beszel/password";
          GH_TOKEN = "pass://Personal/GH_TOKEN/API Key";
        };
      in
      {
        home.packages = with pkgs; [
          gh
          jq
          nodejs
          proton-pass-cli
          python3
          uv
        ];

        programs.claude-code = {
          enable = true;

          # Wraps the real binary to source `passEnv` (above) before every start. `settings.env`
          # wouldn't work for this: `programs.claude-code.settings` is plain JSON, so any value
          # there would be stored in the Nix store in plaintext.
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
                wrapProgram $out/bin/claude --run ${lib.escapeShellArg "source ${passEnv}"}
              '';
            }
            // {
              inherit (unwrapped) version;
            };

          # Global CLAUDE.md: tells every session how secrets reach it.
          context = ''
            # Secrets

            Secrets reach you only through Proton Pass, using your own agent access token. Never read
            agenix secret files, `~/.local/share/proton-pass-cli`, or the user's keyring. Never use the
            user's own pass-cli session (don't unset or override `PROTON_PASS_SESSION_DIR`), and never
            ask for a secret to be pasted into the chat.

            - `$GH_TOKEN`, `$BESZEL_API_KEY` and `$BESZEL_PASSWORD` are already set at startup when
              available.
            - For any other secret, pass a `pass://<vault>/<item>/<field>` reference and give a short,
              specific reason. The reason is logged in Pass:
              - `PROTON_PASS_AGENT_REASON='<why>' FOO='pass://Vault/Item/field' pass-cli run -- <command>`
                (preferred, because it masks the value in output)
              - `PROTON_PASS_AGENT_REASON='<why>' pass-cli item view 'pass://Vault/Item/field'`
            - If pass-cli says there's no session or the session expired (sessions last 2 hours), run
              `pass-cli login`. It reads `$PROTON_PASS_PERSONAL_ACCESS_TOKEN`.
            - If `$PROTON_PASS_PERSONAL_ACCESS_TOKEN` is unset, or an item isn't accessible, stop and ask
              the user to fix it (for example by granting the item with
              `pass-cli agent access grant <agent> --vault-name <vault> --item-title <item>`). Don't look
              for the secret somewhere else.
          '';

          enableMcpIntegration = true;

          # Claude-specific MCP servers (as opposed to `my.mcp-servers`, which
          # holds servers shared with other MCP-integrated programs like OpenCode).
          mcpServers = {
            # Inherits $GH_TOKEN, which the `claude` wrapper resolved through the agent token.
            github.command = "${pkgs.writeShellScript "github-mcp-server-wrapper" ''
              export GITHUB_PERSONAL_ACCESS_TOKEN="''${GH_TOKEN:-}"
              exec ${pkgs.github-mcp-server}/bin/github-mcp-server stdio
            ''}";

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

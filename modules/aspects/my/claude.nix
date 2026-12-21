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
      (den.batteries.unfree [ "claude-code" ])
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
        # to renew it) creates or renews the agent with the user's session, grants it `agentVault`,
        # and writes the token to `tokenFile`. From then on, everything goes through `claude-pass`,
        # so any Claude frontend that can run commands uses the same path.
        #
        # Nothing here lists the secrets: whatever the user puts in `agentVault` is what Claude can
        # read, and Claude discovers it with `claude-pass secrets`. Nothing is resolved ahead of
        # time or cached; each use is its own read, logged in Pass with its reason, so removing an
        # item or revoking the agent takes effect immediately.
        agentName = "claude-code";
        # The vault the agent is granted. It has to be a whole vault: an item granted on its own
        # lands in a share of its own, and `pass://` references (which `claude-pass run` needs) only
        # look up vaults.
        agentVault = "Claude Code";
        # pass-cli as the agent: its own session in $XDG_RUNTIME_DIR (tmpfs, cleared at logout), never
        # the user's ~/.local/share/proton-pass-cli. `fs` keeps the session's DB key next to it, not in
        # the user's keyring. The token is only handed to `login`; other commands, like the program
        # `run` starts, never see it. pass-cli refuses to log in over an existing session, even an
        # expired one, so `login` logs out first, under a lock so concurrent logins don't interleave.
        # Sessions share one agent session, so when it expires several log in at once; each would log
        # out the one before it. So `login` is skipped if another one succeeded in the last minute (a
        # stamp file in the session dir, which `claude-pass-setup` clears along with the session).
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
            exec ${flock} "$dir.lock" ${pkgs.runtimeShell} -c '
              stamp="$1"
              shift
              if [ -n "$(find "$stamp" -newermt "-1 minute" 2>/dev/null)" ]; then
                echo "claude-pass: already logged in by another session just now." >&2
                exit 0
              fi
              ${passCli} logout >/dev/null 2>&1
              ${passCli} "$@" && touch "$stamp"
            ' claude-pass "$dir/.claude-pass-login" "$@"
          fi
          # `git …` and `gh …` run signed in to GitHub with the "GH CLI" token: `gh` reads $GH_TOKEN,
          # and git signs in through `gh auth git-credential`. pass-cli resolves the reference and
          # masks the token in the output. The reason defaults to the command.
          case "''${1:-}" in
            git | gh)
              PROTON_PASS_AGENT_REASON="''${PROTON_PASS_AGENT_REASON:-$*}" \
                GH_TOKEN=${lib.escapeShellArg ghCliTokenRef} exec ${passCli} run -- "$@"
              ;;
          esac
          # `secrets` lists the vault's items (titles and types, no values); `secrets <title>` shows
          # one item's note, type and field names, never their values. The second is a read, so it
          # needs PROTON_PASS_AGENT_REASON like any other.
          if [ "''${1:-}" = secrets ]; then
            set -o pipefail
            if [ $# -eq 1 ]; then
              ${passCli} item list --vault-name ${lib.escapeShellArg agentVault} --output json 2> >(grep -v 'Error listing folders' >&2) |
                ${lib.getExe pkgs.jq} -r '.items[] | "\(.title)\t(\(.item_type))"'
            else
              ${passCli} item view --vault-name ${lib.escapeShellArg agentVault} --item-title "$2" --output json |
                ${lib.getExe pkgs.jq} '.item.content | {
                  title,
                  note,
                  type: (.content | keys[0]),
                  fields: ([.content[] | to_entries[] | select(.key != "sections" and .value != "" and .value != [] and .value != null) | .key]
                    + [.content[].sections[]? | .section_name as $s | .section_fields[] | if $s == "" then .name else "\($s).\(.name)" end]
                    + [.extra_fields[]?.name])
                }'
            fi
            exit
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

          By default, uses your own pass-cli session to create the "${agentName}" agent (or renew it,
          which stops the old token working), create the "${agentVault}" vault if it's missing, and
          grant the agent read access to it. Claude can read whatever you put in that vault.

          --paste        Prompt for a token made elsewhere (pass.proton.me > Settings > Access tokens)
                         instead. Set up the vault and its access yourself.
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
            # Proton allows duplicate agent and vault names (`create` makes a second one), so each is
            # created only when none has the name, matched as a quoted JSON string. A failed list
            # stops here rather than looking empty, which would create a duplicate.
            list() {
              local out
              if ! out="$(user_pass "$1" list --output json 2>&1)"; then
                echo "Couldn't list your $1s:" >&2
                echo "$out" >&2
                exit 1
              fi
              printf '%s\n' "$out"
            }
            agents="$(list agent)"
            if grep -qF ${lib.escapeShellArg (builtins.toJSON agentName)} <<<"$agents"; then
              action=renew done_msg="Renewed the ${agentName} agent. Its old token no longer works."
            else
              action=create done_msg="Created the ${agentName} agent."
            fi
            if ! out="$(user_pass agent "$action" ${agentName} --expiration "$expiration" 2>&1)"; then
              echo "Couldn't $action the ${agentName} agent:" >&2
              echo "$out" >&2
              exit 1
            fi
            echo "$done_msg"
            token="$(grep -m1 -oE 'pst_[^[:space:]"]+' <<<"$out" || :)"
            if [ -z "$token" ]; then
              echo "Couldn't find the token in pass-cli's output. Create one in the web app and rerun with --paste." >&2
              exit 1
            fi
            vaults="$(list vault)"
            if ! grep -qF ${lib.escapeShellArg (builtins.toJSON agentVault)} <<<"$vaults"; then
              user_pass vault create --name ${lib.escapeShellArg agentVault} >/dev/null
              echo "Created the ${agentVault} vault."
            fi
            # A renewed agent keeps its vault access (Pass refuses a second grant), so only a new
            # agent needs it.
            if [ "$action" = create ]; then
              if grant_out="$(user_pass agent access grant ${agentName} --vault-name ${lib.escapeShellArg agentVault} 2>&1)"; then
                echo "Granted the ${agentName} agent read access to the ${agentVault} vault."
              else
                echo "Granting the ${agentVault} vault failed. Grant it in the web app (Settings > Access tokens):" >&2
                echo "$grant_out" >&2
              fi
            fi
          fi

          case "$token" in
            pst_*) ;;
            *)
              echo "That doesn't look like an access token (pst_...)." >&2
              exit 1
              ;;
          esac

          save() {
            install -d -m 700 ${lib.escapeShellArg (dirOf tokenFile)}
            (umask 077 && printf '%s\n' "$token" >${lib.escapeShellArg "${tokenFile}.tmp"})
            mv ${lib.escapeShellArg "${tokenFile}.tmp"} ${lib.escapeShellArg tokenFile}
            # Drop Claude's current session so the next lookup logs in with the new token.
            rm -rf "''${XDG_RUNTIME_DIR:-/run/user/$UID}/claude-proton-pass"
            echo "Saved the token to ${tokenFile}. New Claude sessions will use it."
          }

          # Logs in with the token in a throwaway session.
          check() {
            local tmp ok=0
            tmp="$(mktemp -d)"
            PROTON_PASS_SESSION_DIR="$tmp" PROTON_PASS_KEY_PROVIDER=fs PROTON_PASS_PERSONAL_ACCESS_TOKEN="$token" \
              ${passCli} login >/dev/null 2>&1 || ok=1
            PROTON_PASS_SESSION_DIR="$tmp" PROTON_PASS_KEY_PROVIDER=fs ${passCli} logout >/dev/null 2>&1 || :
            rm -rf "$tmp"
            return "$ok"
          }

          if [ -n "$paste" ]; then
            # Nothing was renewed, so the saved token still works: keep it unless the new one logs in.
            if ! check; then
              echo "The token didn't log in to Proton Pass. Nothing was saved." >&2
              exit 1
            fi
            save
          else
            # A create or renew has already killed any old token, so save the new one even if the
            # check fails (say, a network blip); exiting without saving would lose it.
            save
            if ! check; then
              echo "Warning: the new token didn't log in to Proton Pass. Check your connection, or rerun this." >&2
              exit 1
            fi
          fi
        '';
        flock = lib.getExe' pkgs.util-linux "flock";
        # `claude-pass gh` and `claude-pass git` use their own token. Unlike the MCP server's, it has
        # the Workflows permission, so pushes that touch .github/workflows/ go through.
        ghCliTokenRef = "pass://${agentVault}/GH CLI/API Key";
        # MCP servers don't get anything from the hook, so the GitHub one reads its token itself
        # each time it starts (in the background, so the few-second lookup doesn't hold up the session).
        # It logs in first if the agent session is missing or expired.
        githubMcpServer = pkgs.writeShellScript "github-mcp-server" ''
          view() {
            PROTON_PASS_AGENT_REASON='GitHub MCP server start' \
              ${lib.getExe claudePass} item view ${lib.escapeShellArg githubTokenRef} 2>/dev/null
          }
          token="$(view)" || { ${lib.getExe claudePass} login >/dev/null 2>&1 && token="$(view)"; } || token=
          export GITHUB_PERSONAL_ACCESS_TOKEN="$token"
          exec ${lib.getExe pkgs.github-mcp-server} stdio
        '';
        # Fixed reference: the GitHub MCP server starts on its own, with no Claude to look the
        # token up. OpenCode's GitHub MCP server reads the same item.
        githubTokenRef = "pass://${agentVault}/GitHub MCP Server/API Key";
        passCli = lib.getExe' pkgs.proton-pass-cli "pass-cli";
        # Claude Code runs `$CLAUDE_ENV_FILE` before each of the session's Bash commands. This clears
        # secrets inherited from wherever Claude was started (like fish's $GH_TOKEN, read with the
        # user's own session, and $GITHUB_TOKEN, which `gh` also reads), so every secret Claude uses
        # comes through `claude-pass`. `gh` has no stored login, so it's logged out unless Claude runs
        # it as `claude-pass gh` (or git as `claude-pass git`).
        sessionStartHook = pkgs.writeShellScript "claude-pass-session-start" ''
          [ -n "''${CLAUDE_ENV_FILE:-}" ] || exit 0
          echo 'unset GH_TOKEN GITHUB_TOKEN GITHUB_PERSONAL_ACCESS_TOKEN' >>"$CLAUDE_ENV_FILE"
        '';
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
          # Unwrapped: secrets are read through `claude-pass` when they're used, the SessionStart hook
          # (in `settings.hooks` below) clears inherited ones, and MCP servers and plugins are
          # personal plugins under ~/.claude/skills. So the desktop app, which never runs this
          # binary, gets the same setup.
          package = inputs.claude-code-nix.packages.${pkgs.stdenv.hostPlatform.system}.claude-code;

          # Global CLAUDE.md: tells every session how secrets reach it.
          context = lib.mkIf useProtonPass ''
            # Secrets

            Secrets reach you only through Proton Pass, using your own agent access token via
            `claude-pass` (pass-cli with your own agent session). Never use plain `pass-cli`, which is
            the user's own session. Never read agenix secret files, `~/.local/share/proton-pass-cli`,
            the user's keyring, or the token file itself, and never ask for a secret to be pasted into
            the chat.

            - No secrets are set in your environment; inherited ones are cleared at session start. Fetch
              each secret when you use it, and only for the command that needs it.
            - Your secrets are the items in the "${agentVault}" vault. Discover them without printing
              any value:
              - `claude-pass secrets` lists the items.
              - `PROTON_PASS_AGENT_REASON='<why>' claude-pass secrets '<item title>'` shows an item's
                note, type and field names. Read the note: it says what the secret is for and how to
                use it.
              - Reference a field as `pass://${agentVault}/<item title>/<field>`.
            - `gh` is logged out on its own, and git signs in to GitHub through `gh`, so plain git
              commands that talk to GitHub fail.
              - Run those (`push`, `fetch`, `pull`, `clone`) as
                `PROTON_PASS_AGENT_REASON='<why>' claude-pass git -C <repo path> push …`. It's git with
                the agent's "GH CLI" token. Pass the repo with `-C` rather than `cd … &&`, which worktree
                sessions' git checks refuse.
              - Run every `gh` command as `PROTON_PASS_AGENT_REASON='<why>' claude-pass gh …`. Both use
                the "GH CLI" item in the vault (`${ghCliTokenRef}`), which can also push changes to
                `.github/workflows/`. Don't pass a different `GH_TOKEN`; the GitHub MCP server's token
                (`${githubTokenRef}`) is for the MCP server only.
            - To use a secret, pass its `pass://` reference and give a short, specific reason. The
              reason is logged in Pass:
              - `PROTON_PASS_AGENT_REASON='<why>' FOO='pass://Vault/Item/field' claude-pass run -- <command>`
                (preferred, because it masks the value in output)
              - `PROTON_PASS_AGENT_REASON='<why>' claude-pass item view 'pass://Vault/Item/field'`
            - If it says there's no session or the session expired (agent sessions last 2 hours), run
              `claude-pass login`, then retry.
            - If `claude-pass login` says there's no token, stop and ask the user to run
              `claude-pass-setup`. If a secret you need isn't in the vault, ask the user to add it to the
              "${agentVault}" vault in Proton Pass. Don't look for the secret anywhere else.
          '';

          enableMcpIntegration = true;

          # Claude-specific MCP servers (as opposed to `my.mcp-servers`, which
          # holds servers shared with other MCP-integrated programs like OpenCode).
          mcpServers = {
            github = lib.mkIf useProtonPass { command = "${githubMcpServer}"; };
            nixos.command = "${pkgs.mcp-nixos}/bin/mcp-nixos";
          };

          plugins.ponytail = inputs.ponytail;

          settings = {
            agentPushNotifEnabled = true;
            autoUpdaterStatus = "disabled";
            enableWorkflows = true;

            hooks = lib.mkIf useProtonPass {
              SessionStart = [
                {
                  hooks = [
                    {
                      command = "${sessionStartHook}";
                      timeout = 120;
                      type = "command";
                    }
                  ];
                }
              ];
            };

            inputNeededNotifEnabled = true;

            permissions = {
              allow = [
                "Bash(git:*)"
                "Bash(nix:*)"
              ];

              defaultMode = "auto";
            };

            # The push notifications above only fire while Remote Control is connected.
            remoteControlAtStartup = true;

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

            theme = "auto";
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

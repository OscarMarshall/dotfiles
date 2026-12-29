let
  # Not a real mailbox - PocketBase (what Beszel's hub is built on) only validates the shape of
  # `USER_EMAIL`, never delivers to it. A fixed literal (not derived from `host.domain`) so
  # claude.nix can reference the exact same string independently without needing this file's own
  # `let` bindings - see that file's own comment on this value.
  adminEmail = "admin@beszel.local";
  hubPort = 8090;
in
{
  my.beszel =
    {
      administrators,
      global ? false,
    }:
    { host, ... }: {
      # The hub's PocketBase database, moved off the root disk once by `migrateFrom` before the
      # hub starts.
      dataset = {
        group = "beszel-hub";
        migrateFrom = "/var/lib/private/beszel-hub";
        name = "beszel-hub";
        pool = "metalminds";
        units = [ "beszel-hub" ];
        user = "beszel-hub";
      };

      nixos =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        let
          # Shared head of every oneshot below: wait for the hub, then log in as the PocketBase
          # superuser Beszel's first-run migration creates from USER_EMAIL/USER_PASSWORD (alongside
          # the `users` admin of the same name) - the superuser because DISABLE_PASSWORD_AUTH shuts
          # password login to `users`, and because only it can edit a collection's OAuth2 config.
          # Leaves `$hub_url` and `$token` set. Needs `beszel-hub.env` as the unit's EnvironmentFile.
          hubLogin = ''
            set -euo pipefail
            hub_url="http://127.0.0.1:${toString hubPort}"

            attempt=1
            max_attempts=60
            until ${pkgs.curl}/bin/curl -fs "$hub_url/api/health" >/dev/null; do
              if [ "$attempt" -ge "$max_attempts" ]; then
                echo "beszel-hub never became healthy after $max_attempts attempts" >&2
                exit 1
              fi
              attempt=$((attempt + 1))
              sleep 1
            done

            token="$(
              ${pkgs.curl}/bin/curl -fsS -X POST "$hub_url/api/collections/_superusers/auth-with-password" \
                -H 'Content-Type: application/json' \
                -d "$(${pkgs.jq}/bin/jq -cn --arg identity ${lib.escapeShellArg adminEmail} --arg password "$USER_PASSWORD" '{identity:$identity,password:$password}')" \
                | ${pkgs.jq}/bin/jq -r '.token'
            )"
          '';
        in
        {
          services.beszel = {
            agent = {
              enable = true;

              environment = {
                HUB_URL = "http://127.0.0.1:${toString hubPort}";
                # Written by beszel-fetch-hub-key.service below, once the hub has actually
                # minted one - see that service's own comment for why this one piece still
                # can't be done through the Terraform provider (my.terranix below).
                KEY_FILE = "/var/lib/beszel-agent/id_ed25519.pub";
                # Netdata's stock `unit_name=!*` matcher (see the old netdata.nix, now removed)
                # matched nothing by design until overridden - Beszel's own default is unset
                # (undocumented whether that means "everything" or "nothing"), so this pins it to
                # the same "watch every unit" intent explicitly rather than relying on a guess.
                SERVICE_PATTERNS = "*";
                SYSTEM_NAME = host.name;
                # `TOKEN_FILE`, not `environmentFile`: the latter wires straight into systemd's
                # `EnvironmentFile=`, which only parses `KEY=VALUE` lines - `beszel-agent-token`'s
                # raw `openssl rand -hex 32` output has no `TOKEN=` prefix, so that would leave
                # `$TOKEN` unset (or fail the file's parse outright). The hub only accepts it once
                # beszel-agent-register.service below has registered it against Terraform's
                # `beszel_system`.
                TOKEN_FILE = config.age.secrets.beszel-agent-token.path;
              };

              smartmon.enable = true;
            };

            hub = {
              enable = true;
              # PocketBase's database (`beszel_data/`: systems, their history, users), on the
              # `beszel-hub` dataset below.
              dataDir = "/metalminds/beszel-hub";

              environment = {
                # Used for links in Beszel's own emails/notifications, not for routing - nginx
                # still fronts the real traffic.
                APP_URL = "https://beszel.${host.name}.${host.domain}";
                # Authentik's OIDC button (beszel-configure-oauth below) is the only way into the
                # `users` collection. Machine logins (Terraform, the oneshots below, Claude Code)
                # authenticate as the PocketBase superuser instead, which this doesn't affect.
                DISABLE_PASSWORD_AUTH = "true";
                # With password login off and Authentik the only provider, the login page starts
                # the OAuth flow by itself - but in a popup opened from a timer, not a click, which
                # browsers block, so the tile (and any visit) just sat on the login page. This makes
                # it a same-window redirect instead, back to the site root (`/` in `redirect-paths`
                # below).
                OAUTH_DISABLE_POPUP = "true";
                # Left off on purpose (no USER_CREATION): an Authentik login only links to an
                # existing account with the same email - each administrator's, created by
                # Terraform (`beszel_user` below) with the admin role an OAuth-created account
                # could never get (OAUTH_DEFAULT_USER_ROLE refuses `admin`).
                USER_EMAIL = adminEmail;
              };

              environmentFile = config.age.secrets."beszel-hub.env".path;
            };
          };

          systemd = {
            # Posts to Discord whenever a system unit ends up `failed`, a restart loop that ran out of
            # starts included (harmony.nix's start limit): none of Beszel's alert kinds covers a failed
            # service. A host-wide drop-in gives every service `OnFailure=`; the notifier's own drop-in
            # clears it again (drop-ins apply in file-name order across both directories), so a failed
            # notification can't start another. Uses the webhook Beszel's notifications use
            # (`beszel-discord-webhook`, Shoutrrr's `discord://<token>@<id>`).
            packages = [
              (pkgs.writeTextDir "etc/systemd/system/service.d/10-notify-failure.conf" ''
                [Unit]
                OnFailure=notify-failure@%n.service
              '')
              (pkgs.writeTextDir "etc/systemd/system/notify-failure@.service.d/20-no-recursion.conf" ''
                [Unit]
                OnFailure=
              '')
            ];

            # Only the hub's own SSH public key still needs a raw REST call: it's minted at
            # runtime (nothing to pre-seed via agenix) and, unlike system/alert management
            # below, `leo-lem/terraform-provider-beszel` doesn't model the `/api/beszel/getkey`
            # route at all (it only covers Beszel's PocketBase collections, and this is a custom
            # route outside them - see that provider's own README). Authenticates as the
            # PocketBase superuser (see `hubLogin` above).
            #
            # Runs as the same static `beszel-agent` user the agent itself runs as (created by
            # nixpkgs' own module whenever `SERVICE_PATTERNS`/systemd monitoring isn't disabled),
            # so it can write into the agent's own `StateDirectory` without a separate user/ACL to
            # manage.
            services = {
              # Merges into terranix.nix's own generic "${host.name}-tf-apply" unit (its `after`
              # only routes through nginx/authentik, the two "fixed choke points everything else
              # already routes through" per its own comment - beszel talks to its hub directly on
              # 127.0.0.1, bypassing both, so it needs its own entry here instead). Without this,
              # an apply that races a cold boot can run before beszel-hub has bootstrapped the
              # `USER_EMAIL` admin account, and `data.beszel_user.admin` below (a REQUIRED lookup)
              # fails outright rather than treating "no such user yet" as absent - caught by the
              # apply's own plan-retry loop either way, but this closes the race instead of
              # depending on that loop's ~40s budget being enough.
              "${host.name}-tf-apply" = {
                after = [ "beszel-hub.service" ];
                requires = [ "beszel-hub.service" ];
              };

              beszel-agent = {
                # Racing beszel-fetch-hub-key: `wantedBy = multi-user.target` on the agent's own
                # upstream module unit starts it in parallel with everything else on this same
                # target - without this, the agent can start (and fail to read KEY_FILE, or read a
                # stale one from a previous boot) before this has written this boot's copy.
                #
                # Deliberately NOT also ordered after beszel-agent-register.service (and so
                # "${host.name}-tf-apply.service", which that waits on) - the upstream module's own
                # `Restart = "on-failure"; RestartSec = "30s";` already retries a rejected token
                # every 30s, the same way terranix.nix's own apply retries a transient failure
                # rather than needing perfect ordering (see its own comment on why ordering alone
                # was never enough there either).
                after = [ "beszel-fetch-hub-key.service" ];
                requires = [ "beszel-fetch-hub-key.service" ];
              };

              # Ties the agent's token to the `beszel_system` Terraform manages - the provider has no
              # resource for the `fingerprints` record that does that. It used to be a universal token
              # instead, but the hub answers a universal token it can't match to a fingerprint by
              # creating a brand-new system of its own, so the agent's first connect landed on an
              # unmanaged duplicate `${host.name}` (invisible to the administrators, holding all the
              # data) while Terraform's stayed empty and down. A per-system token can only ever bind
              # to the system it's registered against: until this has run, the hub just rejects the
              # agent and it retries (see `beszel-agent` above).
              #
              # Wanted by the Terraform apply (not only at boot), since that's what creates the system
              # in the first place. Leaves an existing registration alone, so the fingerprint the hub
              # pinned on the agent's first connect survives. If the system doesn't exist yet - that
              # apply failed, or stopped at its destroy guard and the system only appears once
              # someone runs `nix run .#${host.name}-tf` by hand, which never starts this - it keeps
              # retrying every 30s until it does, instead of exiting and waiting for the next boot.
              beszel-agent-register = {
                description = "Register ${host.name}'s Beszel agent token with its Terraform-managed system";

                wantedBy = [
                  "multi-user.target"
                  "${host.name}-tf-apply.service"
                ];

                after = [
                  "beszel-hub.service"
                  "${host.name}-tf-apply.service"
                ];

                requires = [ "beszel-hub.service" ];

                serviceConfig = {
                  DynamicUser = true;
                  EnvironmentFile = config.age.secrets."beszel-hub.env".path;

                  ExecStart = pkgs.writeShellScript "beszel-agent-register" ''
                    ${hubLogin}
                    agent_token="$(< "$CREDENTIALS_DIRECTORY/agent-token")"

                    api() {
                      ${pkgs.curl}/bin/curl -fsS -H "Authorization: $token" "$@"
                    }

                    # Only systems shared with the admin account, as before the switch to a superuser
                    # login (which sees all of them): Terraform's always includes it (`beszel_system`
                    # below), while an unmanaged duplicate the hub made on its own doesn't.
                    mapfile -t systems < <(
                      api -G "$hub_url/api/collections/systems/records" \
                        --data-urlencode ${lib.escapeShellArg "filter=name = '${host.name}' && users.email ?= '${adminEmail}'"} \
                        | ${pkgs.jq}/bin/jq -r '.items[].id'
                    )

                    case "''${#systems[@]}" in
                      0)
                        echo "No ${host.name} system yet - Terraform hasn't created it; retrying in 30s." >&2
                        exit 75 # EX_TEMPFAIL - see RestartForceExitStatus below
                        ;;
                      1) system="''${systems[0]}" ;;
                      *)
                        echo "Several systems named ${host.name} (''${systems[*]}) - delete all but Terraform's." >&2
                        exit 1
                        ;;
                    esac

                    registered="$(
                      api -G "$hub_url/api/collections/fingerprints/records" \
                        --data-urlencode "filter=system = '$system' && token = '$agent_token'" \
                        | ${pkgs.jq}/bin/jq '.totalItems'
                    )"

                    if [ "$registered" -gt 0 ]; then
                      echo "Agent token already registered with system $system."
                      exit 0
                    fi

                    api -X POST "$hub_url/api/collections/fingerprints/records" \
                      -H 'Content-Type: application/json' \
                      -d "$(${pkgs.jq}/bin/jq -cn --arg system "$system" --arg token "$agent_token" '{system:$system,token:$token,fingerprint:""}')" \
                      >/dev/null
                    echo "Registered agent token with system $system."
                  '';

                  LoadCredential = "agent-token:${config.age.secrets.beszel-agent-token.path}";
                  # Only the "no system yet" exit retries; anything else (e.g. duplicate systems)
                  # needs a human, so it fails once and stays failed rather than looping.
                  RestartForceExitStatus = 75;
                  RestartSec = "30s";
                  Type = "oneshot";
                };
              };

              # Beszel's OAuth guide has you add the provider by hand in PocketBase's admin UI (the
              # `users` collection's OAuth2 options) - no env var or file reaches it, and the Terraform
              # provider only covers records, not collection settings. The same edit through
              # PocketBase's collections API is idempotent, so this just reasserts it every boot and
              # every time the config changes. It sticks across hub restarts: Beszel's own startup
              # rewrite of the `users` collection (DISABLE_PASSWORD_AUTH etc.) reloads it from the DB
              # first, leaving `oauth2` as stored here.
              #
              # `email` must come back verified (`oidc.email-verified` on the virtual host below) or
              # PocketBase ignores it, and the login can't find the administrator's account.
              beszel-configure-oauth =
                let
                  authentik = "https://${config.services.authentik.nginx.host}/application/o";
                in
                {
                  description = "Point ${host.name}'s Beszel hub at Authentik for OIDC login";
                  wantedBy = [ "multi-user.target" ];
                  after = [ "beszel-hub.service" ];
                  requires = [ "beszel-hub.service" ];
                  # A regenerated client secret keeps the same /run/agenix path, so nothing else
                  # would re-run this to hand the hub the new value.
                  restartTriggers = [ config.age.secrets.beszel-oidc-client-secret.file ];

                  serviceConfig = {
                    DynamicUser = true;
                    EnvironmentFile = config.age.secrets."beszel-hub.env".path;

                    ExecStart = pkgs.writeShellScript "beszel-configure-oauth" ''
                      ${hubLogin}

                      ${pkgs.jq}/bin/jq -n --rawfile secret "$CREDENTIALS_DIRECTORY/client-secret" '{
                        oauth2: {
                          enabled: true,
                          providers: [{
                            name: "oidc",
                            displayName: "Authentik",
                            clientId: "beszel",
                            clientSecret: ($secret | rtrimstr("\n")),
                            authURL: "${authentik}/authorize/",
                            tokenURL: "${authentik}/token/",
                            userInfoURL: "${authentik}/userinfo/",
                            pkce: true
                          }]
                        }
                      }' | ${pkgs.curl}/bin/curl -fsS -X PATCH "$hub_url/api/collections/users" \
                        -H "Authorization: $token" -H 'Content-Type: application/json' --data-binary @- \
                        >/dev/null
                      echo "Configured Authentik as the users collection's OIDC provider."
                    '';

                    LoadCredential = "client-secret:${config.age.secrets.beszel-oidc-client-secret.path}";
                    RemainAfterExit = true;
                    Type = "oneshot";
                  };
                };

              beszel-fetch-hub-key = {
                description = "Fetch ${host.name}'s Beszel hub SSH public key for the local agent";
                wantedBy = [ "multi-user.target" ];
                after = [ "beszel-hub.service" ];
                requires = [ "beszel-hub.service" ];

                serviceConfig = {
                  EnvironmentFile = config.age.secrets."beszel-hub.env".path;

                  ExecStart = pkgs.writeShellScript "beszel-fetch-hub-key" ''
                    ${hubLogin}

                    key_tmp="$(mktemp "$STATE_DIRECTORY/id_ed25519.pub.XXXXXX")"
                    ${pkgs.curl}/bin/curl -fsS -H "Authorization: $token" "$hub_url/api/beszel/getkey" \
                      | ${pkgs.jq}/bin/jq -r '.key' > "$key_tmp"
                    chmod 444 "$key_tmp"
                    mv -f "$key_tmp" "$STATE_DIRECTORY/id_ed25519.pub"
                  '';

                  Group = "beszel-agent";
                  RemainAfterExit = true;
                  StateDirectory = "beszel-agent";
                  Type = "oneshot";
                  User = "beszel-agent";
                };
              };

              # Upstream runs the hub as a `DynamicUser`, whose files a dataset can't be owned by
              # (the same change prowlarr.nix makes): a fixed `beszel-hub` user instead. Upstream's
              # own sandbox stays, `ProtectSystem = "strict"` included, with `dataDir` writable.
              beszel-hub.serviceConfig = {
                DynamicUser = lib.mkForce false;
                Group = "beszel-hub";
                StateDirectory = lib.mkForce [ ];
              };
            };

            services."notify-failure@" = {
              description = "Post %i's failure to Discord";

              script = ''
                unit=$1
                # `OnFailure=` also fires on each crash of a unit that `Restart=` brings back
                # (systemd's default `RestartMode=normal`), which by now is restarting again: only
                # a unit that stays failed - out of restarts or starts, or with none - is reported.
                [ "$(systemctl show -p ActiveState --value "$unit")" = failed ] || exit 0
                webhook=$(< ${config.age.secrets.beszel-discord-webhook.path})
                webhook=''${webhook#discord://}
                result=$(systemctl show -p Result --value "$unit")
                message="${host.name}: $unit failed ($result). See: journalctl -b -u $unit"
                ${pkgs.curl}/bin/curl -fsS --retry 3 -H 'Content-Type: application/json' \
                  -d "$(${pkgs.jq}/bin/jq -cn --arg content "$message" '{$content}')" \
                  "https://discord.com/api/webhooks/''${webhook#*@}/''${webhook%@*}"
              '';

              scriptArgs = "%i";
              serviceConfig.Type = "oneshot";
              # Started once per crash of a restarting unit (above), so its own start limit would
              # refuse the one message that matters, after the unit's last start.
              unitConfig.StartLimitIntervalSec = 0;
            };
          };

          users = {
            groups.beszel-hub = { };

            users.beszel-hub = {
              group = "beszel-hub";
              isSystemUser = true;
            };
          };
        };

      secrets = { secrets, ... }: {
        beszel-agent-token = {
          generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 32";
          # Read directly by the agent process (`environmentFile` above), not by systemd itself,
          # so it has to be owned by the static `beszel-agent` user. Not `intermediary = true;` -
          # unlike `beszel-password` (which only ever gets read at generation time via a
          # downstream secret's `deps.<name>.file`), this one is ALSO read directly by
          # `beszel-agent.service` on harmony itself via `environmentFile` above, so it needs a
          # real rekeyed copy for harmony - `intermediary` skips producing one, same class of bug
          # `seerr-oidc-client-secret`/`home-assistant-oidc-client-secret` avoid for the same
          # reason.
          group = "beszel-agent";
          owner = "beszel-agent";
        };

        # Beszel's alert notifications are configured entirely through its web UI (Settings >
        # Notifications) using Shoutrrr URL schemas - there's no environment variable, config
        # file, or (per leo-lem/terraform-provider-beszel's own schema - it models `emails` on
        # `user_settings`, nothing for webhook URLs) Terraform resource that reaches them. This
        # secret exists purely so the one remaining manual step - pasting this value into
        # Settings > Notifications, once - doesn't also require hand-converting Discord's webhook
        # URL into Shoutrrr's `discord://token@id` format:
        # `agenix decrypt secrets/generated/beszel-discord-webhook.age`.
        beszel-discord-webhook.generator = {
          dependencies = { inherit (secrets) discord-webhook-url; };

          script =
            {
              lib,
              decrypt,
              deps,
              ...
            }:
            ''
              webhook_url="$(${decrypt} ${lib.escapeShellArg deps.discord-webhook-url.file})"
              id="$(printf '%s' "$webhook_url" | sed -E 's#.*/webhooks/([0-9]+)/([^/?]+).*#\1#')"
              token="$(printf '%s' "$webhook_url" | sed -E 's#.*/webhooks/([0-9]+)/([^/?]+).*#\2#')"
              printf 'discord://%s@%s\n' "$token" "$id"
            '';
        };

        "beszel-hub.env".generator = {
          dependencies = { inherit (secrets) beszel-password; };

          script =
            {
              lib,
              decrypt,
              deps,
              ...
            }:
            ''
              printf 'USER_PASSWORD=%s\n' "$(${decrypt} ${lib.escapeShellArg deps.beszel-password.file})"
            '';
        };

        # beszel-configure-oauth.service reads it on harmony to hand to the hub, as well as feeding
        # Authentik's side as a Terraform variable.
        beszel-oidc-client-secret = {
          generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 32";
          settings.terraform = "variable";
        };

        # Named to match, literally, what leo-lem/terraform-provider-beszel itself reads
        # (BESZEL_PASSWORD - see its own docs) via `settings.terraform = true;` below, not just
        # this repo's own `env-var-for` convention - the provider authenticates to the hub as
        # this same admin account (my.terranix below), so one secret now serves both consumers.
        beszel-password = {
          generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 32";
          settings.terraform = true;
        };

        # Reused from the old netdata.nix - same Discord app, so the primitive secret itself
        # (obtained from Discord's own UI) doesn't need to change, only what derives from it.
        discord-webhook-url = {
          intermediary = true;
          rekeyFile = ../../../secrets/discord-webhook-url.age;
        };
      };

      # Manages the parts of Beszel's setup that DO have a real REST surface -
      # leo-lem/terraform-provider-beszel (an unofficial, single-maintainer, but
      # registry-published and acceptance-tested provider; see its README for what's modeled and
      # why) - closing the "enable/tune alert thresholds" manual step from this aspect's first
      # version. What it can't reach: the hub's own SSH key (beszel-fetch-hub-key.service above)
      # and Discord/webhook notification config (beszel-discord-webhook above) - neither has a
      # resource or route this provider (or, as far as could be found, any other) exposes.
      terranix = { lib, ... }: {
        data = {
          # Each administrator's email is read off their Authentik account rather than written
          # down here - it has to match the `email` claim an OIDC login brings exactly, and
          # Authentik is where it can change (self-service "Change sign-in email"), so the next
          # apply follows it instead of the login silently breaking.
          authentik_user = lib.genAttrs administrators (username: {
            inherit username;
          });

          beszel_user.admin.email = adminEmail;
        };

        # `password` isn't set here - the provider reads it from BESZEL_PASSWORD (see that
        # secret's own comment); `endpoint`/`email` aren't secret, so they're set directly
        # rather than round-tripped through an env var, same reasoning as authentik.nix's own
        # `provider.authentik.url`.
        provider.beszel = {
          email = adminEmail;
          endpoint = "http://127.0.0.1:${toString hubPort}";
        };

        resource = {
          # Conservative starting thresholds for a home NAS, not tuned against real data yet -
          # revisit once Beszel has actually been collecting metrics for a while. No ZFS entry:
          # `name`'s documented enum (Status/CPU/Memory/Disk/Temperature/Bandwidth/GPU/
          # LoadAvg1/5/15/Battery) has no ZFS-specific kind, so whether pool-health alerting -
          # the entire reason for this migration (see #772) - is reachable through this
          # resource at all is still unconfirmed; check the hub UI directly once deployed.
          #
          # Owned by each administrator rather than the bootstrap admin account: an alert notifies
          # through its owner's own Settings > Notifications, and the administrators are who
          # actually sign in (through Authentik's OIDC) to fill that in.
          beszel_alert = lib.listToAttrs (
            lib.concatMap (
              username:
              map
                (
                  alert:
                  lib.nameValuePair "${username}-${host.name}-${alert.name}" (
                    {
                      system = "\${beszel_system.${host.name}.id}";
                      user = "\${beszel_user.${username}.id}";
                    }
                    // alert
                  )
                )
                [
                  # `min`/`value` explicit (not left unset, unlike this provider's own docs example
                  # for a Status alert) to route around a real provider bug: Beszel's API always
                  # returns 0 for an alert's unset numeric fields rather than omitting them (or
                  # returning null), and the provider's Read trusts that 0 as a real value - so an
                  # alert created with these genuinely unset comes back holding 0 on the very next
                  # read, which OpenTofu then rejects outright ("Provider produced inconsistent
                  # result after apply ... .min: was null, but now cty.NumberIntVal(0)"). Setting
                  # them to 0 up front makes planned and applied state agree from the start; for a
                  # binary up/down check, 0 reads naturally anyway (no lag, no threshold).
                  {
                    min = 0;
                    name = "Status";
                    value = 0;
                  }
                  {
                    min = 10;
                    name = "CPU";
                    value = 90;
                  }
                  {
                    min = 10;
                    name = "Memory";
                    value = 90;
                  }
                  {
                    min = 10;
                    name = "Disk";
                    value = 90;
                  }
                  {
                    min = 5;
                    name = "Temperature";
                    value = 80;
                  }
                ]
            ) administrators
          );

          beszel_system.${host.name} = {
            inherit (host) name;
            host = "127.0.0.1";
            users = [ "\${data.beszel_user.admin.id}" ] ++ map (username: "\${beszel_user.${username}.id}") administrators;
          };

          # The account each administrator's Authentik login links to, by email. Its password is
          # never used (DISABLE_PASSWORD_AUTH), but Beszel requires one - kept in Terraform's own
          # (encrypted) state rather than as an agenix secret, since nothing outside Terraform ever
          # needs to read it.
          beszel_user = lib.genAttrs administrators (username: {
            email = "\${data.authentik_user.${username}.email}";
            password = "\${random_password.beszel-${username}.result}";
            role = "admin";
            verified = true;
          });

          random_password = lib.listToAttrs (
            map (username: lib.nameValuePair "beszel-${username}" { length = 32; }) administrators
          );
        };

        terraform.required_providers = {
          beszel = {
            # Full hostname required, same reasoning (and same fix) as jellyfin.nix's own
            # `registry.terraform.io/ThePhaseless/jellyfin` - OpenTofu's own default registry
            # (registry.opentofu.org, what a bare "leo-lem/beszel" source resolves against)
            # doesn't mirror this provider either: `tofu init` failed outright with "provider
            # registry.opentofu.org/leo-lem/beszel: provider not found" until this was qualified.
            source = "registry.terraform.io/leo-lem/beszel";
            version = "0.3.0";
          };

          random = {
            source = "hashicorp/random";
            version = "3.9.1";
          };
        };
      };

      virtual-host = {
        inherit global;
        group = "Infra";

        homepage = {
          description = "System monitoring & alerts";
          # No `widget`, unlike netdata.nix's: Homepage's Beszel widget needs a `systemId` that
          # only exists once Terraform has actually applied `beszel_system.${host.name}` above -
          # a value in Terraform's own state, which this static config has no way to read. Add
          # one by hand later (Settings > Widgets in Homepage's docs) once that id is known, if
          # live stats on the tile are worth it over just linking through.
        };

        host = host.name;
        icon = "beszel.svg";
        label = "Beszel";
        name = "beszel";

        # Not `protected`: Beszel logs in through Authentik itself (beszel-configure-oauth above),
        # and forward-auth on top would only mean signing in twice. `/api/oauth2-redirect` is the
        # callback Beszel's OAuth guide says to register for its popup flow; `/` is where the
        # same-window flow (`OAUTH_DISABLE_POPUP` above) comes back to. Authentik only lets its
        # `admin` group authorize (this is an "Infra" app - see authentik.nix's `binding-entries-for`).
        oidc = {
          client-secret = "beszel-oidc-client-secret";
          email-verified = true;

          redirect-paths = [
            "/"
            "/api/oauth2-redirect"
          ];
        };

        port = hubPort;
      };
    };
}

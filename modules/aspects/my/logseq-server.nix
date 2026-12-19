# Self-hosted Logseq (the DB-graph version): the web app plus the sync server, signing in through
# Authentik instead of Logseq's own AWS Cognito pool, so nothing depends on logseq.com. Packaged by
# Krsnik/logseq-flake, which patches the clients to take any OIDC issuer (OAuth device flow) - see
# its README and docs/self-hosted-identity.md.
#
# Sync runs as `logseq-sync-worker` (upstream's Cloudflare Worker build on wrangler's local
# runtime), not the plainer Node adapter: only the worker serves the REST API (`/api-docs`) and the
# MCP server (`/mcp`). The two have incompatible storage, so switching later means re-uploading
# every graph. The API and MCP only see graphs uploaded WITHOUT end-to-end encryption.
#
# Desktop/Android clients are a separate step (my.logseq): they need the flake's patched build with
# this issuer baked in. Until then, the web app is the client - and the one the flake proves end to
# end (`checks.login`).
{ lib, inputs, ... }: {
  # Not following our nixpkgs: the flake's pnpm/Maven dependency hashes are fixed-output and tied to
  # the exact pnpm/clojure versions in ITS nixpkgs, so an override could break them. Built from
  # source either way - there's no binary cache.
  flake-file.inputs.logseq-flake = {
    url = "github:Krsnik/logseq-flake";

    inputs = {
      flake-parts.follows = "flake-parts";
      import-tree.follows = "import-tree";
    };
  };

  my.logseq-server =
    {
      global ? false,
    }:
    { host, ... }:
    let
      client-id = "logseq";
      dataDir = "/metalminds/logseq";
      # Like romm.nix's `url`, `global` SWITCHES the served hostname instead of adding an alias:
      # the web app's origin has to be listed on Authentik's provider (CORS, below) and baked into
      # desktop builds later, so it needs exactly one canonical name.
      host-for = name: if global then "${name}.${host.domain}" else "${name}.${host.name}.${host.domain}";
      # Every origin a client signs in from. Authentik allows CORS on its discovery/token/userinfo
      # endpoints only for the scheme+host+port of the provider's redirect URIs, so these double as
      # redirect URIs below. `lsp://logseq.com` is the desktop app's origin (Electron), for my.logseq
      # later. Android (Capacitor's `http://localhost`) isn't listed - no Android client yet.
      origins = [
        "https://${web-url}"
        "lsp://logseq.com"
      ];
      sync-port = 8794;
      sync-url = host-for "logseq-sync";
      web-port = 8795;
      web-url = host-for "logseq";
    in
    {
      includes = [
        {
          # The sync server's own hostname - a second `virtual-host`, since one aspect contributes
          # one record. No Homepage tile: nothing to browse there except `/api-docs`.
          virtual-host = {
            inherit global;
            host = host.name;
            # Graph assets (images, PDFs) upload through here.
            maxBodySize = "100M";
            name = "logseq-sync";
            port = sync-port;
            url = sync-url;
            # Live sync is a WebSocket (`wss://` derived from the sync URL).
            websockets = true;
          };
        }
      ];

      # wrangler's local runtime keeps every graph in SQLite (D1 + Durable Objects) plus files (R2)
      # under `state/` - the only copy of the synced graphs on the server side. Copying live SQLite
      # can tear it, so the backup stops the worker for the few seconds a local copy takes, then
      # backs up only that copy (same idea as headscale.nix's `.backup` of its live DB). Not
      # backup.nix's `sqlite`: the graphs' blob files have to match their SQLite, so everything is
      # copied while the worker is stopped.
      dataset = {
        backup = { config, ... }: {
          backupCleanupCommand = "rm -rf ${dataDir}/.backup";

          backupPrepareCommand = ''
            set -e
            ${config.systemd.package}/bin/systemctl stop logseq-sync-worker.service
            trap '${config.systemd.package}/bin/systemctl start logseq-sync-worker.service' EXIT
            rm -rf ${dataDir}/.backup
            cp -a ${dataDir}/state ${dataDir}/.backup
          '';

          # The rest of `dataDir` is the launcher's symlink farm into the Nix store.
          exclude = [ "${dataDir}/state" ];

          # For `restore-logseq` (backup.nix): the restored copy back in place of `state/`. Checked
          # first, so a snapshot without a copy can't wipe the live graphs. `cp -a` above kept the
          # `logseq` owner, so a plain `mv` is enough.
          restoreCommand = ''
            if [ ! -d ${dataDir}/.backup ]; then
              echo "this snapshot has no copy of ${dataDir}/state" >&2
              exit 1
            fi
            rm -rf ${dataDir}/state
            mv ${dataDir}/.backup ${dataDir}/state
          '';
        };

        group = "logseq";
        name = "logseq";
        pool = "metalminds";
        units = [ "logseq-sync-worker" ];
        user = "logseq";
      };

      nixos =
        { config, ... }:
        let
          # Authentik's per-provider issuer - WITH its trailing slash, which is how it writes `iss`
          # into every token, and the servers compare `iss` exactly.
          issuer = "https://${config.services.authentik.nginx.host}/application/o/${client-id}/";
        in
        {
          imports = [
            inputs.logseq-flake.nixosModules.logseq-sync-worker
            inputs.logseq-flake.nixosModules.logseq-webapp
          ];

          services = {
            logseq-sync-worker = {
              inherit dataDir;
              enable = true;
              group = "logseq";
              oidcClientId = client-id;
              oidcIssuer = issuer;
              oidcJwksUrl = "${issuer}jwks/";
              port = sync-port;
              # MCP clients reject OAuth metadata whose `resource` isn't the URL they connected to,
              # and behind nginx the worker would otherwise see its own listen address.
              publicUrl = "https://${sync-url}";
              # A fixed user rather than the module's DynamicUser: `dataDir` is a ZFS dataset
              # outside /var/lib, which the `dataset` above creates and chowns to this user.
              user = "logseq";
            };

            logseq-webapp = {
              enable = true;

              clientConfig = {
                # The host answering `POST /file-sync/user_info` - the web app's own nginx stubs it.
                # Without it the app signs in but never syncs.
                apiDomain = web-url;
                cognitoClientId = client-id;
                # WITHOUT the trailing slash, unlike `issuer`: the client appends
                # `/.well-known/openid-configuration` itself, and Authentik doesn't route `//`.
                oidcIssuer = lib.removeSuffix "/" issuer;
                syncUrl = "https://${sync-url}";
              };

              port = web-port;
            };

            # Authentik's device-authorization endpoint (`DeviceView`) is the one OAuth endpoint it
            # never adds CORS headers to, unlike its token/userinfo/discovery views. The web app
            # calls it straight from the browser to start sign-in, so without this the browser
            # discards the reply and login stalls at step one. Echo the origin back only for
            # Logseq's own origins. The request is a simple form POST (no preflight), so nothing
            # has to answer OPTIONS.
            nginx = {
              appendHttpConfig = ''
                map $http_origin $logseq_device_cors_origin {
                  default "";
                  ${lib.concatMapStrings (origin: ''"${origin}" $http_origin;'' + "\n") origins}
                }
              '';

              # An `add_header` here drops every inherited one (nginx.nix's site-wide security
              # headers), so they're restored - same as romm.nix's own location. An empty value
              # (any other origin) makes nginx omit the header.
              virtualHosts.${config.services.authentik.nginx.host}.locations."= /application/o/device/" = {
                extraConfig = ''
                  add_header Strict-Transport-Security $hsts_header;
                  add_header Referrer-Policy origin-when-cross-origin;
                  add_header X-Frame-Options DENY;
                  add_header X-Content-Type-Options nosniff;
                  add_header Access-Control-Allow-Origin $logseq_device_cors_origin always;
                  add_header Vary Origin always;
                '';

                # authentik-nix's own upstream (its `/` location proxies to the same).
                proxyPass = "https://authentik";
              };
            };
          };

          # The launcher binds every interface unless told otherwise; only nginx needs it.
          systemd.services.logseq-sync-worker.environment.SYNC_WORKER_IP = "127.0.0.1";

          users = {
            groups.logseq = { };

            users.logseq = {
              group = "logseq";
              isSystemUser = true;
            };
          };
        };

      # Logseq's Authentik application, outside virtual-host.nix's `oidc` (which only builds
      # confidential clients with exact redirect URIs): this one is a PUBLIC client (desktop/web
      # apps can't keep a secret) using the device grant, plus loopback redirects for MCP clients.
      # Reuses authentik.nix's flows, signing key and `admin` group.
      terranix = {
        data.authentik_property_mapping_provider_scope.logseq-defaults.managed_list = [
          "goauthentik.io/providers/oauth2/scope-email"
          # Lets the client's refresh token outlive the Authentik session.
          "goauthentik.io/providers/oauth2/scope-offline_access"
          "goauthentik.io/providers/oauth2/scope-openid"
          # `preferred_username`, which the patched client and server use as the user name.
          "goauthentik.io/providers/oauth2/scope-profile"
        ];

        resource = {
          authentik_application.logseq = {
            group = "Infra";
            meta_icon = "https://cdn.jsdelivr.net/gh/homarr-labs/dashboard-icons/svg/logseq.svg";
            meta_launch_url = "https://${web-url}";
            name = "Logseq";
            protocol_provider = "\${authentik_provider_oauth2.logseq.id}";
            slug = client-id;
          };

          # This provider's authorization flow: a consent screen on EVERY sign-in. With the
          # implicit-consent flow the other providers use, opening a device link someone else
          # started (`/application/o/device?code=...`) while logged in would silently hand THEIR
          # copy of Logseq your tokens ("device code phishing"). Authentik's own explicit-consent
          # flow doesn't stop that either: its consent stage is `expiring`, so after the first
          # approval it skips the screen for weeks. This mirrors that flow's blueprint
          # (`default-provider-authorization-explicit-consent`), with `always_require`.
          authentik_flow.logseq-authorization = {
            authentication = "require_authenticated";
            designation = "authorization";
            name = "logseq-authorization";
            slug = "logseq-authorization";
            title = "Allow Logseq";
          };

          authentik_flow_stage_binding.logseq-consent = {
            order = 0;
            stage = "\${authentik_stage_consent.logseq.id}";
            target = "\${authentik_flow.logseq-authorization.uuid}";
          };

          # Admins only - with no binding at all, any Authentik account (including one a Discord
          # login just enrolled) could sign in and store graphs here.
          authentik_policy_binding.logseq-admin = {
            group = "\${authentik_group.admin.id}";
            order = 0;
            target = "\${authentik_application.logseq.uuid}";
          };

          # The REST API and MCP check these in the access token's `scope` claim (MCP clients
          # request them, from the worker's `scopes_supported`). Authentik only grants a requested
          # scope that has a mapping attached, so they need one even though they add no claims.
          authentik_property_mapping_provider_scope = {
            logseq-read = {
              description = "Read your Logseq graphs";
              expression = "return {}";
              name = "Logseq: read";
              scope_name = "logseq/read";
            };

            logseq-write = {
              description = "Change your Logseq graphs";
              expression = "return {}";
              name = "Logseq: write";
              scope_name = "logseq/write";
            };
          };

          authentik_provider_oauth2.logseq = {
            # The device code's lifetime - Authentik's default (`minutes=1`) is too short to finish
            # a login in the browser before the client's polling gives up.
            access_code_validity = "minutes=10";
            # Cognito's own lifetime, which upstream's refresh logic is tuned for.
            access_token_validity = "hours=1";

            allowed_redirect_uris =
              # MCP clients (Claude Code, opencode) sign in with auth code + PKCE on a loopback
              # port. `\x3a` instead of a literal `:` is load-bearing: Authentik's CORS check
              # `urlparse`s every redirect URI, and a `:\d+` (or any `[`) in the host part raises
              # there - a 500 on every browser token request.
              [
                {
                  matching_mode = "regex";
                  redirect_uri_type = "authorization";
                  url = ''http://(localhost|127\.0\.0\.1)\x3a\d+/.*'';
                }
              ]
              ++ map (origin: {
                matching_mode = "strict";
                redirect_uri_type = "authorization";
                url = origin;
              }) origins;

            authorization_flow = "\${authentik_flow.logseq-authorization.uuid}";
            client_id = client-id;
            client_type = "public";

            grant_types = [
              "authorization_code"
              "refresh_token"
              "urn:ietf:params:oauth:grant-type:device_code"
            ];

            invalidation_flow = "\${data.authentik_flow.default-invalidation-flow.id}";
            name = "Logseq";
            property_mappings = "\${concat(data.authentik_property_mapping_provider_scope.logseq-defaults.ids, [authentik_property_mapping_provider_scope.logseq-read.id, authentik_property_mapping_provider_scope.logseq-write.id])}";
            # authentik.nix's keypair (it's only declared there while some `oidc` virtual-host
            # exists, which harmony always has). Without one, tokens are HS256-signed with the
            # client secret, which the servers' RS256 check rejects.
            signing_key = "\${data.authentik_certificate_key_pair.signing.id}";
          };

          authentik_stage_consent.logseq = {
            mode = "always_require";
            name = "logseq-consent";
          };
        };
      };

      virtual-host = {
        inherit global;
        group = "Infra";
        homepage.description = "Notes & outliner";
        host = host.name;
        icon = "logseq.svg";
        label = "Logseq";
        name = "logseq";
        port = web-port;
        url = web-url;
      };
    };
}

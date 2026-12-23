{
  my.prowlarr =
    {
      global ? false,
    }:
    { host, ... }:
    let
      inherit (host) domain;
      port = 9696;
    in
    {
      # Prowlarr's own state (its SQLite databases and config.xml), moved off the root disk once by
      # `migrateFrom` before prowlarr starts.
      dataset = {
        group = "prowlarr";
        migrateFrom = "/var/lib/private/prowlarr";
        name = "prowlarr";
        pool = "metalminds";
        units = [ "prowlarr" ];
        user = "prowlarr";
      };

      nixos = { config, lib, ... }: {
        services = {
          flaresolverr.enable = true;

          prowlarr = {
            enable = true;
            environmentFiles = [ config.age.secrets."prowlarr.env".path ];

            settings = {
              # Prowlarr only reaches this vhost via nginx (its port isn't opened in the
              # firewall), and every such request already passed the Authentik forward-auth gate
              # in front of it - so Prowlarr's own login is pure redundancy.
              # `auth.required = "DisabledForLocalAddresses"` used to paper over that by treating
              # loopback-proxied requests as local, but ASP.NET Core's forwarded-headers
              # middleware rewrites the remote address from nginx's X-Forwarded-For header before
              # that check runs, so "local" actually tracked the real client's address - true from
              # the LAN, false the moment access came from anywhere else, which is why the login
              # started reappearing. `auth.method = "External"` (unlisted in Prowlarr's own UI,
              # but a real, supported value) sidesteps the IP heuristic entirely: Prowlarr treats
              # every request as already authenticated, full stop, leaving Authentik as the sole
              # real gate - matching what this was always supposed to do. `required` is pinned to
              # "Enabled" alongside it (rather than left unset) so nothing falls back to
              # Prowlarr's own persisted config.xml value, which could still be the old
              # "DisabledForLocalAddresses" - it's moot once `method` already authenticates every
              # request, but keeps that heuristic from silently reappearing if it ever weren't.
              auth = {
                method = "External";
                required = "Enabled";
              };

              server = { inherit port; };
            };
          };
        };

        # Upstream runs Prowlarr as a `DynamicUser`, whose files a dataset can't be owned by, and its
        # custom `dataDir` is a bind mount started at boot, before the dataset (or its one-time copy)
        # need exist. So: a fixed `prowlarr` user, pointed straight at the dataset. Upstream's own
        # hardening stays; only `ProtectSystem = "strict"` came from `DynamicUser` alone, so it's
        # set here (Prowlarr parses responses from many third-party trackers).
        systemd.services.prowlarr = {
          serviceConfig = {
            DynamicUser = lib.mkForce false;
            ExecStart = lib.mkForce "${lib.getExe config.services.prowlarr.package} -nobrowser -data=/metalminds/prowlarr";
            Group = "prowlarr";
            ProtectSystem = "strict";
            ReadWritePaths = [ "/metalminds/prowlarr" ];
            StateDirectory = lib.mkForce [ ];
            User = "prowlarr";
          };

          unitConfig.RequiresMountsFor = lib.mkForce [ "/metalminds/prowlarr" ];
        };

        users = {
          groups.prowlarr = { };

          users.prowlarr = {
            group = "prowlarr";
            isSystemUser = true;
          };
        };
      };

      secrets = { secrets, ... }: {
        prowlarr-api-key = {
          generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 16";

          settings = {
            homepage = "prowlarr";
            terraform = "variable";
          };
        };

        "prowlarr.env".generator = {
          dependencies = { inherit (secrets) prowlarr-api-key; };

          script =
            {
              lib,
              decrypt,
              deps,
              ...
            }:
            ''
              printf 'PROWLARR__AUTH__APIKEY="%s"\n' "$(${decrypt} ${lib.escapeShellArg deps.prowlarr-api-key.file})"
            '';
        };
      };

      # Radarr/Sonarr "Applications" sync, managed via terranix (Nix -> Terraform config, see
      # modules/terranix.nix) and the devopsarr/prowlarr provider - so any indexer added in
      # Prowlarr (still manual for now - see the note below) keeps syncing out to both
      # automatically, instead of that pairing being done by hand in Prowlarr's own UI (Settings >
      # Apps). `sync_level = "fullSync"` matches the pre-existing hand-configured setup (Prowlarr
      # is the source of truth: removing an indexer from Prowlarr removes it from the target app
      # too, not just additive).
      #
      # `RADARR_API_KEY`/`SONARR_API_KEY` are read here as plain resource-attribute values (each
      # target app's OWN API key, which Prowlarr needs as data to authenticate its sync calls) -
      # see radarr.nix's/sonarr.nix's own `terranix` field comments for why those secrets are
      # flagged `settings.terraform = "variable";` rather than left as implicit provider-auth env
      # vars.
      #
      # `base_url`/`prowlarr_url` for Radarr and Sonarr are plain `http://localhost:<port>` -
      # Radarr, Sonarr, and Prowlarr are all NATIVE NixOS services on the same host, sharing the
      # same network namespace, so there's no reason to route this machine-to-machine traffic
      # through nginx/TLS/Authentik's bypass mechanism at all - matches Homepage's own widget
      # fetches (see virtual-host.nix's `homepage.widget.url` on each of those aspects) and the
      # values already configured live before this was brought under Terraform.
      #
      # Bookshelf is different: it runs in a Podman container with its own network namespace.
      # `base_url` (the address PROWLARR uses to reach Bookshelf) can still be `localhost` -
      # Podman publishes its port onto the HOST's own loopback interface, and Prowlarr is a native
      # host process. `prowlarr_url` (the address BOOKSHELF ITSELF uses to reach Prowlarr, embedded
      # into the indexer config Prowlarr pushes to it, for when Bookshelf later runs a search)
      # can't be `localhost` though - from inside Bookshelf's own container that's the container's
      # loopback, not harmony's, so this one keeps the external HTTPS domain (reachable from inside
      # the container's network namespace like any other outbound connection).
      #
      # `sync_categories`/`anime_sync_categories` (Sonarr only) are pinned to the actual live
      # values (inventoried via `tofu plan` after importing) rather than a generic guess, so
      # applying doesn't narrow what's already configured. Bookshelf's own categories are still a
      # guess (brand new resources, no live value to match) - standard Newznab Books categories for
      # the ebook instance, Audio/Audiobook for the audiobook one - adjust either once real
      # indexers are inventoried (see the `indexers` note below).
      #
      # This resource already exists by hand in the running instance; applying without importing
      # first would create a duplicate (same situation `authentik_outpost.embedded` was in - see
      # authentik.nix's comment on that resource). One-time, per resource, via
      # `nix develop .#<host>-tf` (AUTHENTIK_TOKEN-style env sourcing is automatic, see
      # modules/terranix.nix's `prefixText`):
      #
      #   tofu import prowlarr_application_radarr.radarr <id>                          # GET /api/v1/applications
      #   tofu import prowlarr_application_sonarr.sonarr <id>                          # GET /api/v1/applications
      #   tofu import prowlarr_application_readarr.bookshelf-audiobooks <id>           # GET /api/v1/applications
      #   tofu import prowlarr_application_readarr.bookshelf-ebooks <id>               # GET /api/v1/applications
      #
      # Indexers themselves (`prowlarr_indexer_*`) aren't managed here yet - each of the existing
      # ones needs its own tracker credentials turned into age secrets, and the least error-prone
      # way to get their current config right is importing it from the live instance rather than
      # hand-typing it:
      #
      #   1. Add one `import { to = prowlarr_indexer_x.name; id = "<id>"; }` block per existing
      #      indexer (IDs from `GET /api/v1/indexer`).
      #   2. `tofu plan -generate-config-out=indexers.tf.json` (OpenTofu 1.7+; this repo pins
      #      1.12.3) writes out the actual live resource bodies, credentials included, to a
      #      throwaway file.
      #   3. Hand-port each generated resource into this field, moving credential fields into new
      #      age secrets (`settings.terraform = "variable";`) the same way
      #      discord-client-secret/plex-token work in authentik.nix.
      #   4. Delete the generated file (it holds plaintext credentials) and re-run `tofu plan` to
      #      confirm no diff.
      terranix = { host, ... }: {
        provider.prowlarr = {
          api_key = "\${var.PROWLARR_API_KEY}";
          url = "https://prowlarr.${host.name}.${domain}";
        };

        resource = {
          prowlarr_application_radarr.radarr = {
            api_key = "\${var.RADARR_API_KEY}";
            # radarr.nix's own `port` (7878), kept as a literal since aspects can't
            # read each other's `let` bindings. Update this if
            # radarr.nix's port ever changes.
            base_url = "http://localhost:7878";
            name = "Radarr";
            prowlarr_url = "http://localhost:${toString port}";

            sync_categories = [
              2000
              2010
              2020
              2030
              2040
              2045
              2050
              2060
              2070
              2080
              2090
            ];

            sync_level = "fullSync";
          };

          prowlarr_application_readarr = {
            # The two Bookshelf (Readarr) instances - see bookshelf.nix. `sync_categories` differ per
            # instance since each is a single-purpose app, not the usual one-Readarr-does-everything
            # setup: standard Newznab Books categories for the ebook instance, Audio/Audiobook for the
            # audiobook one - adjust either once real indexers are inventoried (see the `indexers` note
            # above).
            bookshelf-audiobooks = {
              api_key = "\${var.BOOKSHELF_AUDIOBOOKS_API_KEY}";
              # bookshelf.nix's own `port` (8788), kept as a literal since aspects can't
              # read each other's `let` bindings. Update this
              # if bookshelf.nix's audiobooks port ever changes.
              base_url = "http://localhost:8788";
              name = "Bookshelf (Audiobooks)";
              prowlarr_url = "https://prowlarr.${host.name}.${domain}";
              sync_categories = [ 3030 ];
              sync_level = "fullSync";
            };

            bookshelf-ebooks = {
              api_key = "\${var.BOOKSHELF_EBOOKS_API_KEY}";
              # bookshelf.nix's own `port` (8787), kept as a literal since aspects can't
              # read each other's `let` bindings. Update this
              # if bookshelf.nix's ebooks port ever changes.
              base_url = "http://localhost:8787";
              name = "Bookshelf (Ebooks)";
              prowlarr_url = "https://prowlarr.${host.name}.${domain}";

              sync_categories = [
                7000
                7010
                7020
                7030
                7040
                7050
                7060
              ];

              sync_level = "fullSync";
            };
          };

          prowlarr_application_sonarr.sonarr = {
            # Live-configured anime categories (Anime, per Sonarr's own separate
            # `anime_sync_categories` field) - kept distinct from `sync_categories` below since
            # devopsarr's schema treats them as two separate lists.
            anime_sync_categories = [ 5070 ];
            api_key = "\${var.SONARR_API_KEY}";
            # sonarr.nix's own `port` (8989), kept as a literal since aspects can't
            # read each other's `let` bindings. Update this if
            # sonarr.nix's port ever changes.
            base_url = "http://localhost:8989";
            name = "Sonarr";
            prowlarr_url = "http://localhost:${toString port}";

            sync_categories = [
              5000
              5010
              5020
              5030
              5040
              5045
              5050
              5090
            ];

            sync_level = "fullSync";
          };
        };

        terraform.required_providers.prowlarr.source = "devopsarr/prowlarr";

        variable = {
          BOOKSHELF_AUDIOBOOKS_API_KEY.sensitive = true;
          BOOKSHELF_EBOOKS_API_KEY.sensitive = true;
          # RADARR_API_KEY/SONARR_API_KEY are also declared by radarr.nix/sonarr.nix's own
          # `terranix` fields (for their OWN providers' auth) - redeclared here too, defensively,
          # since both are read as plain resource-attribute values above and this aspect shouldn't
          # depend on include order/completeness elsewhere. Two aspects declaring the same
          # `sensitive = true;` for the same variable merge fine (identical definitions, not a
          # conflict).
          PROWLARR_API_KEY.sensitive = true;
          RADARR_API_KEY.sensitive = true;
          SONARR_API_KEY.sensitive = true;
        };
      };

      virtual-host = {
        inherit global port;

        # Prowlarr serves its own REST API under /api, and proxies per-indexer Torznab requests
        # under /<indexerId>/api and .torrent/.nzb fetches under /<indexerId>/download; nginx.nix
        # lets all three through the Authentik forward-auth gate untouched since these are called
        # directly with an API key, machine-to-machine, with no browser session to carry an
        # Authentik cookie.
        bypassAuthPaths = [
          "^/api"
          "^/[0-9]+/api"
          "^/[0-9]+/download"
        ];

        group = "Arr Stack";

        homepage = {
          description = "Indexer manager/proxy";

          widget = {
            api-key = true;
            type = "prowlarr";
            # Hit Prowlarr directly rather than through nginx/Authentik, since Homepage's
            # server-side widget fetch has no browser session to pass the forward-auth gate.
            url = "http://127.0.0.1:${toString port}";
          };
        };

        host = host.name;
        icon = "prowlarr.svg";
        label = "Prowlarr";
        name = "prowlarr";
        protected = true;
        # Prowlarr's UI keeps a SignalR (WebSocket) connection open for live queue/activity
        # updates - without this, nginx's recommendedProxySettings clears the Connection header
        # (see nginx.nix's `proxyWebsockets` comment) and the upgrade is refused.
        websockets = true;
      };
    };
}

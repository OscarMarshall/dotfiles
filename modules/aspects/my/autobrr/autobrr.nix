{
  my.autobrr =
    {
      global ? false,
    }:
    { host, ... }:
    let
      port = 7474;
    in
    {
      nixos =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        let
          database = "autobrr";
          dsn = "host=${socketDir} dbname=${database} user=${database} sslmode=disable";
          socketDir = "/run/postgresql";
        in
        {
          services = {
            autobrr = {
              enable = true;

              settings = {
                inherit port;
                checkForUpdates = true;
                # The shared host Postgres (my.postgresql) instead of `autobrr.db` in its state dir, over
                # the Unix socket with peer auth: upstream's DynamicUser runs as `autobrr`, the same
                # name as the role below, so no password (autobrr leaves an empty one out of the DSN).
                # `postgresSSLMode` already defaults to "disable", which a socket needs.
                databaseType = "postgres";
                host = "127.0.0.1";
                # autobrr has no URL that starts its OIDC login (the authorize URL is minted per `/config`
                # call), so instead of an Authentik `launch-path` its login page sends you to Authentik on
                # its own - the tile, and any visit, then signs you straight in. `?autoRedirect=false` on
                # the login page still stops it if Authentik is down.
                oidcAutoRedirect = true;
                # Must equal this vhost's own `name` below - authentik.nix sets the OAuth2
                # provider's `client_id` to `vh.name` for every `oidc`-tagged host, unconditionally.
                oidcClientId = "autobrr";
                # Authentik is the only way in, same as before - just via OIDC now rather than
                # forward-auth. No fallback login form worth keeping here, unlike home-assistant.nix:
                # nothing breaks for anyone if autobrr's UI is briefly unreachable.
                oidcDisableBuiltInLogin = true;
                # autobrr's own login can't be handed off to Authentik's forward-auth the way the
                # *arrs' `auth.method = "External"` does (sonarr.nix) - its session middleware only
                # ever trusts its own cookie or an API key, never a proxy header - so sitting behind
                # `protected` just stacked autobrr's login form behind Authentik's. Native OIDC
                # against Authentik is its only way to skip that form. Client secret is NOT here:
                # this TOML lands in the world-readable store - see `systemd.services.autobrr`.
                oidcEnabled = true;
                # Trailing slash matters: go-oidc requires this to match the discovery document's
                # `issuer` byte for byte, and Authentik's carries one (same as immich.nix's own).
                oidcIssuer = "https://${config.services.authentik.nginx.host}/application/o/autobrr/";
                # Single-valued, unlike the provider's own redirect URIs (authentik.nix registers
                # one per hostname) - pinned to the host-qualified name, which every instance of
                # this aspect answers on regardless of `global`.
                oidcRedirectUrl = "https://autobrr.${host.name}.${host.domain}/api/auth/oidc/callback";
                postgresDatabase = database;
                postgresSocket = socketDir;
                postgresUser = database;
              };
            };

            postgresql = {
              enable = true;
              ensureDatabases = [ database ];

              ensureUsers = [
                {
                  ensureDBOwnership = true;
                  name = database;
                }
              ];
            };
          };

          # autobrr reads any `AUTOBRR__<KEY>` env var from a file when suffixed `_FILE` (its
          # config.go `GetEnvStr`), so the secret goes straight from LoadCredential to autobrr
          # with no templating step - upstream's module runs it under DynamicUser, which
          # LoadCredential handles without any user/group plumbing. `%d` is the unit's
          # credentials directory, expanded by systemd itself.
          systemd.services.autobrr = {
            after = [ "postgresql.target" ];
            environment.AUTOBRR__OIDC_CLIENT_SECRET_FILE = "%d/oidc-client-secret";

            # One-time copy of the old SQLite data into Postgres. It has to run as autobrr's own
            # DynamicUser (only it can peer-authenticate as the `autobrr` role, so the tables it
            # creates are owned by that role) and before autobrr first starts on Postgres (its own
            # first start would write rows, and db:convert refuses a non-empty target). The marker
            # stops a re-run; `autobrr.db` itself is kept, so going back is just reverting this.
            # A failed conversion fails the unit rather than starting autobrr on an empty database.
            # db:convert isn't transactional, so each attempt first drops what a failed one left
            # behind - safe, since without the marker autobrr has never run on Postgres. It converts
            # a sanitized copy (`sanitize-sqlite.py`: Postgres refuses the Latin-1 bytes some
            # announces left in `release`), never `autobrr.db` itself.
            # shortcut: delete this preStart and sanitize-sqlite.py once harmony has converted.
            preStart = ''
              if [ -e autobrr.db ] && [ ! -e autobrr.db.converted-to-postgres ]; then
                ${config.services.postgresql.package}/bin/psql '${dsn}' -v ON_ERROR_STOP=1 -c 'DROP OWNED BY CURRENT_USER'
                rm -f autobrr.db.sanitized*
                ${lib.getExe pkgs.python3} -I ${./sanitize-sqlite.py} autobrr.db autobrr.db.sanitized
                ${lib.getExe' config.services.autobrr.package "autobrrctl"} db:convert \
                  --sqlite-db autobrr.db.sanitized \
                  --postgres-url '${dsn}'
                rm -f autobrr.db.sanitized*
                touch autobrr.db.converted-to-postgres
              fi
            '';

            requires = [ "postgresql.target" ];

            serviceConfig = {
              LoadCredential = "oidc-client-secret:${config.age.secrets.autobrr-oidc-client-secret.path}";
              # preStart's relative paths.
              WorkingDirectory = "%S/autobrr";
            };
          };
        };

      # Same shape as immich-oidc-client-secret/seerr-oidc-client-secret: dual-use, fed to
      # Authentik as a Terraform `variable` (authentik.nix's `oidc`-tagged
      # `authentik_provider_oauth2`) AND read by autobrr itself above.
      secrets.autobrr-oidc-client-secret = {
        generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 32";
        settings.terraform = "variable";
      };

      # No `homepage` block: deliberately not a dashboard tile, but `icon`/`group` still feed its
      # Authentik application (see virtual-host.nix). No `label` either - "autobrr" IS the brand's
      # own styling.
      virtual-host = {
        inherit global port;
        group = "Arr Stack";
        host = host.name;
        icon = "https://raw.githubusercontent.com/autobrr/autobrr/develop/web/src/logo.svg";
        name = "autobrr";

        # Requests the matching OAuth2 Provider + Application from Authentik (authentik.nix) in
        # place of the old `protected = true` - see `settings` above for why forward-auth didn't
        # work here. Callback path is autobrr's own `/api/auth/oidc/callback` route.
        oidc = {
          client-secret = "autobrr-oidc-client-secret";
          redirect-paths = [ "/api/auth/oidc/callback" ];
        };
      };
    };
}

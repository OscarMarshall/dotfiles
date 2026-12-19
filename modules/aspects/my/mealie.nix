{ lib, ... }: {
  my.mealie =
    {
      global ? false,
    }:
    { host, ... }:
    let
      dataDir = "/metalminds/mealie";
      port = 9925;

      # Like romm.nix's, `global` SWITCHES the served hostname rather than adding an alias: Mealie
      # builds its one OIDC redirect URI from `BASE_URL` (below), and the OIDC state cookie is
      # scoped to whichever host started the login, so one name has to be canonical.
      url = if global then "mealie.${host.domain}" else "mealie.${host.name}.${host.domain}";
    in
    {
      # Recipe images and other uploads (`DATA_DIR` below). Owned by a static `mealie` user (declared
      # below) instead of the module's `DynamicUser`, which has no fixed name to chown a dataset to
      # ahead of time - same override as seerr.nix's.
      dataset = {
        # The Postgres DB (database.createLocally, default "mealie") lives outside the dataset, so
        # dump it in before each backup - same shape as romm.nix's.
        backup = { config, pkgs, ... }: {
          backupCleanupCommand = "rm -f ${dataDir}/.backup/db.sql";

          backupPrepareCommand = ''
            umask 077
            mkdir -p ${dataDir}/.backup
            ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/pg_dump mealie > ${dataDir}/.backup/db.sql
          '';

          # The inverse of the dump above, for `restore-<dataset>` (backup.nix): a fresh, empty
          # database first, so nothing newer than the dump (a later migration's tables) survives.
          restoreCommand = ''
            ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/dropdb --if-exists --force mealie
            ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/createdb -O mealie mealie
            ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/psql --single-transaction -v ON_ERROR_STOP=1 -d mealie < ${dataDir}/.backup/db.sql
          '';
        };

        group = "mealie";
        name = "mealie";
        pool = "metalminds";
        units = [ "mealie" ];
        user = "mealie";
      };

      nixos = { config, ... }: {
        services.mealie = {
          inherit port;
          enable = true;
          credentialsFile = config.age.secrets."mealie.env".path;
          database.createLocally = true;
          listenAddress = "127.0.0.1";

          settings = {
            # Authentik is the only way in, same as romm.nix: no local password form or sign-up, and
            # the login page bounces straight to Authentik. Roles come from the `groups` claim
            # Authentik's default `profile` scope already emits (see authentik.nix's
            # `oidc-defaults`) - `admin` becomes a Mealie admin, `user` a regular account.
            ALLOW_PASSWORD_LOGIN = false;
            ALLOW_SIGNUP = false;
            BASE_URL = "https://${url}";
            DATA_DIR = dataDir;
            OIDC_ADMIN_GROUP = "admin";
            OIDC_AUTH_ENABLED = true;
            OIDC_AUTO_REDIRECT = true;
            OIDC_CLIENT_ID = "mealie";
            OIDC_CONFIGURATION_URL = "https://${config.services.authentik.nginx.host}/application/o/mealie/.well-known/openid-configuration";
            OIDC_PROVIDER_NAME = "Authentik";
            OIDC_REMEMBER_ME = true;
            OIDC_USER_GROUP = "user";
            TZ = config.time.timeZone;
          };
        };

        systemd.services.mealie.serviceConfig = {
          DynamicUser = lib.mkForce false;
          Group = "mealie";
        };

        users = {
          groups.mealie = { };

          # Also what Postgres peer auth matches the module's `POSTGRES_URL_OVERRIDE` against.
          users.mealie = {
            group = "mealie";
            isSystemUser = true;
          };
        };
      };

      secrets = { secrets, ... }: {
        # Read by Mealie through `mealie.env` below, and by Terraform for Authentik's side.
        mealie-oidc-client-secret = {
          generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 32";
          settings.terraform = "variable";
        };

        "mealie.env".generator = {
          dependencies = { inherit (secrets) mealie-oidc-client-secret; };

          script =
            {
              lib,
              decrypt,
              deps,
              ...
            }:
            ''
              printf 'OIDC_CLIENT_SECRET=%s\n' "$(
                ${decrypt} ${lib.escapeShellArg deps.mealie-oidc-client-secret.file}
              )"
            '';
        };
      };

      virtual-host = {
        inherit global port url;
        group = "Personal";
        homepage.description = "Recipe manager & meal planner";
        host = host.name;
        icon = "mealie.svg";
        label = "Mealie";
        name = "mealie";

        # Native OIDC (no `protected`) - forward-auth on top would mean logging in twice and would
        # break Mealie's API tokens (shopping-list integrations, the mobile apps). `email-verified`:
        # Mealie refuses any login whose `email_verified` claim is false
        # (`OIDC_REQUIRES_EMAIL_VERIFICATION`), which Authentik's stock email mapping always sends.
        oidc = {
          client-secret = "mealie-oidc-client-secret";
          email-verified = true;
          redirect-paths = [ "/login" ];
        };

        # Mealie sets its own session cookie; nginx.nix's blanket SameSite=strict rewrite would drop
        # it on the cross-site redirect back from Authentik and fail the OIDC state check - same as
        # romm.nix.
        preserveCookieFlags = true;
      };
    };
}

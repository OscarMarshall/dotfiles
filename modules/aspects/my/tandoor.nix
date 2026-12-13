{ lib, ... }: {
  my.tandoor =
    {
      administrators ? [ ],
      global ? false,
    }:
    { host, ... }:
    let
      dataDir = "/metalminds/tandoor";
      port = 8095;

      # Like romm.nix's, `global` SWITCHES the served hostname rather than adding an alias: the OIDC
      # state lives in a session cookie scoped to whichever host started the login, so one name has
      # to be canonical.
      url = if global then "tandoor.${host.domain}" else "tandoor.${host.name}.${host.domain}";
    in
    {
      # Uploaded recipe images and files (`MEDIA_ROOT` below), owned by the module's own static
      # `tandoor_recipes` user.
      dataset = {
        # The Postgres DB (database.createLocally, "tandoor_recipes") lives outside the dataset, so
        # dump it in before each backup - same shape as romm.nix's.
        backup = { config, pkgs, ... }: {
          backupCleanupCommand = "rm -f ${dataDir}/.backup/db.sql";

          backupPrepareCommand = ''
            umask 077
            mkdir -p ${dataDir}/.backup
            ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/pg_dump tandoor_recipes > ${dataDir}/.backup/db.sql
          '';
        };

        group = "tandoor_recipes";
        name = "tandoor";
        pool = "metalminds";
        units = [ "tandoor-recipes" ];
        user = "tandoor_recipes";
      };

      nixos = { config, pkgs, ... }: {
        services = {
          # Until any account exists, Tandoor sends every anonymous visitor to `/setup/`, which
          # creates a local superuser for whoever gets there first - on a public hostname, before
          # the first OIDC login. Nobody needs it: accounts come from Authentik (below).
          nginx.virtualHosts.${url}.locations."= /setup/".return = "404";

          tandoor-recipes = {
            inherit port;
            enable = true;
            address = "127.0.0.1";
            database.createLocally = true;

            extraConfig = {
              # The module defaults this to `address`, which would reject every proxied request.
              ALLOWED_HOSTS = url;
              # Authentik is the only way in: allauth's OIDC provider (`SOCIALACCOUNT_PROVIDERS`, in
              # `tandoor.env` below for its client secret), no local password form or sign-up.
              # `ENABLE_SIGNUP` is what lets an OIDC login create an account at all - Authentik's
              # own application bindings already decide who can get that far.
              ENABLE_SIGNUP = 1;
              # Served by Tandoor itself rather than an nginx `alias`, so uploads need a session too.
              GUNICORN_MEDIA = 1;
              MEDIA_ROOT = dataDir;
              SOCIALACCOUNT_ONLY = 1;
              # New accounts join the first space (the household's shared one) as plain users,
              # rather than only getting a private space of their own. There's no group -> role
              # mapping; promote people inside Tandoor.
              SOCIAL_DEFAULT_ACCESS = 1;
              SOCIAL_DEFAULT_GROUP = "user";
              SOCIAL_PROVIDERS = "allauth.socialaccount.providers.openid_connect";
            };
          };
        };

        systemd.services.tandoor-recipes = {
          preStart = lib.mkAfter ''
            # allauth reads its OIDC provider (client secret included) only from this one env var.
            # Built here rather than in an age-generated env file so the Authentik URL can come from
            # `config`; systemd reads `EnvironmentFile`s just before each process it starts, so
            # gunicorn (ExecStart) sees what this ExecStartPre wrote. Single-quoted because systemd's
            # env-file parser would strip the JSON's double quotes.
            ${pkgs.jq}/bin/jq -rn --rawfile secret "$CREDENTIALS_DIRECTORY/oidc-client-secret" \
              -f ${pkgs.writeText "tandoor-oidc-env.jq" ''
                {
                  openid_connect: {
                    OAUTH_PKCE_ENABLED: true,
                    APPS: [{
                      provider_id: "authentik",
                      name: "Authentik",
                      client_id: "tandoor",
                      secret: ($secret | rtrimstr("\n")),
                      settings: {
                        server_url: "https://${config.services.authentik.nginx.host}/application/o/tandoor/.well-known/openid-configuration"
                      }
                    }]
                  }
                }
                | "SOCIALACCOUNT_PROVIDERS='" + tojson + "'"
              ''} > "$RUNTIME_DIRECTORY/oidc.env"
            ${lib.optionalString (administrators != [ ]) ''

              # Tandoor has no OIDC group -> superuser mapping, so promote each administrator (by
              # Authentik username, which allauth takes from `preferred_username`) on every start.
              # An account only exists after its first login, so a brand-new admin needs one
              # restart.
              ${config.services.tandoor-recipes.package}/bin/tandoor-recipes shell -c ${lib.escapeShellArg ''
                from django.contrib.auth.models import User
                User.objects.filter(username__in=${builtins.toJSON administrators}).update(is_staff=True, is_superuser=True)
              ''}
            ''}
          '';

          serviceConfig = {
            EnvironmentFile = [
              config.age.secrets."tandoor.env".path
              # Optional: doesn't exist yet when ExecStartPre itself starts - see `preStart`.
              "-/run/tandoor-recipes/oidc.env"
            ];

            LoadCredential = "oidc-client-secret:${config.age.secrets.tandoor-oidc-client-secret.path}";
          };
        };
      };

      secrets = {
        tandoor-oidc-client-secret = {
          generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 32";
          settings.terraform = "variable";
        };

        "tandoor.env".generator.script =
          { pkgs, ... }: ''printf 'SECRET_KEY=%s\n' "$(${pkgs.openssl}/bin/openssl rand -hex 32)"'';
      };

      virtual-host = {
        inherit global port url;
        group = "Household";
        homepage.description = "Recipe manager & meal planner";
        host = host.name;
        icon = "tandoor-recipes.svg";
        label = "Tandoor";
        name = "tandoor";

        # Native OIDC (no `protected`) - forward-auth would block Tandoor's API tokens (the mobile
        # apps, the browser bookmarklet). `email-verified`: allauth trusts the claim, and an
        # unverified address makes it try to send a confirmation mail, which nothing here is
        # configured to deliver.
        oidc = {
          client-secret = "tandoor-oidc-client-secret";
          email-verified = true;
          redirect-paths = [ "/accounts/oidc/authentik/login/callback/" ];
        };

        # Tandoor sets its own session cookie; nginx.nix's blanket SameSite=strict rewrite would
        # drop it on the cross-site redirect back from Authentik and fail the OIDC state check -
        # same as romm.nix.
        preserveCookieFlags = true;
      };
    };
}

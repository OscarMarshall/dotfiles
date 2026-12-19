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

          # The inverse of the dump above, for `restore-<dataset>` (backup.nix): a fresh, empty
          # database first, so nothing newer than the dump (a later migration's tables) survives.
          restoreCommand = ''
            ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/dropdb --if-exists --force tandoor_recipes
            ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/createdb -O tandoor_recipes tandoor_recipes
            ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/psql --single-transaction -v ON_ERROR_STOP=1 -d tandoor_recipes < ${dataDir}/.backup/db.sql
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
          # So Authentik's tile signs you straight in (`launch-path` below). Tandoor runs allauth
          # headless-only, where no GET starts an OIDC login - only a form POST to the provider
          # redirect endpoint, with Django's CSRF token. This page gets that token the way Tandoor's
          # own login page does (any SPA page sets the `csrftoken` cookie), then submits the form,
          # which answers with a redirect to Authentik. Same idea as storyteller.nix's.
          nginx.virtualHosts.${url}.locations."= /authentik-login" = {
            alias = pkgs.writeText "tandoor-authentik-login.html" ''
              <!DOCTYPE html>
              <html>
                <head>
                  <meta charset="utf-8">
                  <title>Signing in to Tandoor…</title>
                </head>
                <body>
                  <form id="signin" method="POST" action="/_allauth/browser/v1/auth/provider/redirect">
                    <input type="hidden" name="provider" value="authentik">
                    <input type="hidden" name="process" value="login">
                    <input type="hidden" name="callback_url" value="/">
                    <input type="hidden" name="csrfmiddlewaretoken">
                  </form>
                  <p>Signing in… If nothing happens, <a href="/account/login/">go to the login page</a>.</p>
                  <script>
                    fetch("/account/login/", { credentials: "same-origin" })
                      .then(() => {
                        const token = document.cookie.match(/(?:^|; )csrftoken=([^;]+)/)[1];
                        const form = document.getElementById("signin");
                        form.csrfmiddlewaretoken.value = token;
                        form.submit();
                      })
                      .catch(() => location.replace("/account/login/"));
                  </script>
                </body>
              </html>
            '';

            extraConfig = "default_type text/html;";
          };

          tandoor-recipes = {
            inherit port;
            enable = true;
            address = "127.0.0.1";
            database.createLocally = true;

            extraConfig = {
              # Required by `SOCIALACCOUNT_ONLY` (a Django system check - `migrate` refuses to run
              # without it). Authentik already owns the email address, and nothing here could deliver
              # a confirmation mail anyway.
              ACCOUNT_EMAIL_VERIFICATION = "none";
              # The module defaults this to `address`, which would reject every proxied request.
              ALLOWED_HOSTS = url;
              # Authentik is the only way in: allauth's OIDC provider (`SOCIALACCOUNT_PROVIDERS`, built
              # in `preStart` below), no local password form or sign-up.
              # `ENABLE_SIGNUP` is what lets an OIDC login create an account at all - Authentik's
              # own application bindings already decide who can get that far.
              ENABLE_SIGNUP = 1;
              # Served by Tandoor itself rather than an nginx `alias`. Like any Tandoor install, media
              # is public to anyone with a file's URL - which is why it's a subdirectory: everything
              # under MEDIA_ROOT is served, and the backup's `.backup/db.sql` lives in `dataDir`.
              GUNICORN_MEDIA = 1;
              MEDIA_ROOT = "${dataDir}/media";
              SOCIALACCOUNT_ONLY = 1;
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

            # Until any account exists, Tandoor redirects every anonymous page - login included - to
            # `/setup/`, which hands a local superuser to whoever gets there first. A disabled
            # placeholder account (no password) turns both off. Then, since Tandoor has no OIDC group
            # -> superuser mapping, promote each administrator (by Authentik username, which allauth
            # takes from `preferred_username`). An account only exists after its first login, so a
            # brand-new admin needs one restart.
            ${config.services.tandoor-recipes.package}/bin/tandoor-recipes shell -c ${lib.escapeShellArg ''
              from django.contrib.auth.models import User
              if not User.objects.exists():
                  placeholder = User(username="setup-disabled", is_active=False)
                  placeholder.set_unusable_password()
                  placeholder.save()
              User.objects.filter(username__in=${builtins.toJSON administrators}).update(is_staff=True, is_superuser=True)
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
        group = "Personal";
        homepage.description = "Recipe manager & meal planner";
        host = host.name;
        icon = "tandoor-recipes.svg";
        label = "Tandoor";
        name = "tandoor";

        # Native OIDC (no `protected`) - forward-auth would block Tandoor's API tokens (the mobile
        # apps, the browser bookmarklet).
        oidc = {
          client-secret = "tandoor-oidc-client-secret";
          # Served by nginx (`nixos` above), not Tandoor - it starts Tandoor's Authentik login.
          launch-path = "/authentik-login";
          redirect-paths = [ "/accounts/oidc/authentik/login/callback/" ];
        };

        # Tandoor sets its own session cookie; nginx.nix's blanket SameSite=strict rewrite would
        # drop it on the cross-site redirect back from Authentik and fail the OIDC state check -
        # same as romm.nix.
        preserveCookieFlags = true;
      };
    };
}

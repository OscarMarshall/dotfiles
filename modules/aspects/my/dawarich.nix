{ lib, ... }: {
  my.dawarich =
    {
      global ? false,
    }:
    { host, ... }:
    let
      dataDir = "/metalminds/dawarich";
      # Every unit that touches `storage/` - the package symlinks that to `/var/lib/dawarich`, which
      # the module doesn't let us move. `dawarich-init-credentials` never runs: both keys it would
      # generate come from agenix below.
      units = [
        "dawarich-init-db"
        "dawarich-sidekiq-all"
        "dawarich-web"
      ];
      # Like romm.nix's, `global` SWITCHES the served hostname rather than adding an alias: Dawarich
      # takes exactly one `OIDC_REDIRECT_URI`, and the OIDC state lives in a host-scoped session
      # cookie, so a login begun on the other name would fail the state check on return. `global`
      # is also what lets phones post locations (the app, OwnTracks, Overland) from off the LAN.
      url = if global then "dawarich.${host.domain}" else "dawarich.${host.name}.${host.domain}";
    in
    {
      # Dawarich's ActiveStorage files (uploaded imports, generated exports, raw-data archives) and
      # the `imports/watched` drop folder. The location history itself is in Postgres (outside the
      # dataset); `postgres` restores it with these files, from the same instant (backup.nix).
      dataset = {
        inherit units;
        group = "dawarich";
        name = "dawarich";
        pool = "metalminds";
        postgres = "dawarich";
        user = "dawarich";
      };

      nixos = { config, pkgs, ... }: {
        services = {
          dawarich = {
            enable = true;
            # Loaded as systemd credentials, so root-owned age files are fine. Kept in agenix rather
            # than left for `dawarich-init-credentials` to generate on the root disk: the archive key
            # is what decrypts the raw-data archives in the backup, so it has to survive the host.
            archiveEncryptionKeyFile = config.age.secrets.dawarich-archive-encryption-key.path;

            environment = {
              # Authentik is the only way in, same as romm.nix: password login is off on both the web
              # form and the API, which also locks out the `demo@dawarich.app` admin `db:seed` creates.
              # Accounts are created on first OIDC login; Authentik's application bindings decide who
              # gets that far.
              ALLOW_EMAIL_PASSWORD_LOGIN = "false";
              # nginx terminates TLS, but this is what makes Rails mark its session cookie Secure
              # (`force_ssl`) - nginx.nix's own rewrite that would add it is skipped below.
              APPLICATION_PROTOCOL = "https";
              OIDC_CLIENT_ID = "dawarich";
              OIDC_ISSUER = "https://${config.services.authentik.nginx.host}/application/o/dawarich/";
              OIDC_PROVIDER_NAME = "Authentik";
              OIDC_REDIRECT_URI = "https://${url}/users/auth/openid_connect/callback";
            };

            extraEnvFiles = [ config.age.secrets."dawarich.env".path ];
            # The module's own vhost (static `public/`, then the Puma socket) under nginx.nix's
            # vhost for `url`, which adds TLS - same split as romm.nix.
            localDomain = url;
            secretKeyBaseFile = config.age.secrets.dawarich-secret-key-base.path;
          };

          # Authentik's tile (`oidc.launch-path` below) opens this page, which signs straight in.
          # Dawarich has no URL that starts its OIDC login: OmniAuth only starts one on a POST to
          # `/users/auth/openid_connect` carrying the session's Rails CSRF token, and its sign-in page
          # just shows that as a `button_to` form. So fetch the sign-in page (which also sets the
          # session cookie the token belongs to) and submit its Authentik form as-is - same idea as
          # storyteller.nix's. Already signed in, `/users/sign_in` redirects home and there's no form.
          nginx.virtualHosts.${url}.locations."= /authentik-login" = {
            alias = pkgs.writeText "dawarich-authentik-login.html" ''
              <!DOCTYPE html>
              <html>
                <head>
                  <meta charset="utf-8">
                  <title>Signing in to Dawarich…</title>
                </head>
                <body>
                  <p>Signing in… If nothing happens, <a href="/users/sign_in">go to the sign-in page</a>.</p>
                  <script>
                    fetch("/users/sign_in", { credentials: "same-origin" })
                      .then((response) => response.text())
                      .then((html) => {
                        const page = new DOMParser().parseFromString(html, "text/html");
                        const form = page.querySelector('form[action="/users/auth/openid_connect"]');
                        if (!form) return location.replace("/");
                        document.body.append(document.adoptNode(form));
                        form.submit();
                      })
                      .catch(() => location.replace("/users/sign_in"));
                  </script>
                </body>
              </html>
            '';

            extraConfig = "default_type text/html;";
          };
        };

        systemd.services = lib.mkMerge [
          (lib.genAttrs units (unit: {
            # Overlays the dataset on the module's StateDirectory inside each unit's own mount
            # namespace. (`sudo dawarich-rails …` runs outside it, so the console sees an empty
            # `storage/` - fine for user/admin fixes, not for touching files.)
            serviceConfig.BindPaths = [ "${dataDir}:/var/lib/dawarich" ];
          }))
          {
            dawarich-init-db = {
              # The module's tmpfiles rule for this lands on the root disk underneath the bind
              # mount, and the pool isn't imported when tmpfiles runs anyway - recreate it inside
              # the dataset.
              preStart = "mkdir -p /var/lib/dawarich/imports/watched";

              # `db:seed` creates a `demo@dawarich.app` admin whose password is in Dawarich's public
              # source. `ALLOW_EMAIL_PASSWORD_LOGIN` only holds while OIDC is on, which Dawarich
              # decides from `OIDC_CLIENT_SECRET` being set - so if `dawarich.env` ever lost it,
              # password login would quietly come back with that admin usable. Re-randomize its
              # password on every start instead. Not deleted: the seed recreates it while no other
              # user exists.
              script = lib.mkAfter ''
                rails runner 'User.find_by(email: "demo@dawarich.app")&.update!(password: SecureRandom.hex(32))'
              '';
            };
          }
        ];
      };

      secrets = { secrets, ... }: {
        dawarich-archive-encryption-key.generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 64";

        # Read by Dawarich through `dawarich.env`, and by Terraform for Authentik's side.
        dawarich-oidc-client-secret = {
          generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 32";
          settings.terraform = "variable";
        };

        dawarich-secret-key-base.generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 64";

        "dawarich.env".generator = {
          dependencies = { inherit (secrets) dawarich-oidc-client-secret; };

          script =
            {
              lib,
              decrypt,
              deps,
              ...
            }:
            ''
              printf 'OIDC_CLIENT_SECRET=%s\n' "$(
                ${decrypt} ${lib.escapeShellArg deps.dawarich-oidc-client-secret.file}
              )"
            '';
        };
      };

      virtual-host = {
        inherit global url;
        group = "Personal";
        homepage.description = "Location history & timeline";
        host = host.name;
        # Not the .svg: dashboard-icons' SVG is still Dawarich's old map-pin logo; its PNG is the
        # current one.
        icon = "dawarich.png";
        label = "Dawarich";
        # Google Takeout and other bulk imports go up as single files.
        maxBodySize = "10G";
        name = "dawarich";

        # Native OIDC (no `protected`): forward-auth on top would block the tracking apps, which
        # post with an API key rather than a browser session.
        oidc = {
          client-secret = "dawarich-oidc-client-secret";
          launch-path = "/authentik-login";
          redirect-paths = [ "/users/auth/openid_connect/callback" ];
        };

        # The OIDC state rides in Rails' session cookie, which nginx.nix's blanket rewrite would make
        # SameSite=strict - and a strict cookie isn't sent on the redirect back from Authentik.
        # Rails sets Secure itself (`APPLICATION_PROTOCOL` above) and keeps its default Lax.
        preserveCookieFlags = true;
      };
    };
}

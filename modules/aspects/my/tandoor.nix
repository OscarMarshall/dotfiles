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
      url = "tandoor.${host.name}.${host.domain}";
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

      nixos = { config, ... }: {
        services.tandoor-recipes = {
          inherit port;
          enable = true;
          address = "127.0.0.1";
          database.createLocally = true;

          extraConfig = {
            # The module defaults this to `address`, which would reject every proxied request.
            ALLOWED_HOSTS = lib.concatStringsSep "," ([ url ] ++ lib.optional global "tandoor.${host.domain}");
            # Served by Tandoor itself rather than an nginx `alias`, so uploads sit behind the same
            # forward-auth gate as everything else.
            GUNICORN_MEDIA = 1;
            MEDIA_ROOT = dataDir;
            # Authentik is the only way in, same as paperless.nix: nginx.nix's `protected`
            # forward-auth sets this header on every request that passed its gate, and Django's
            # RemoteUserBackend trusts it, auto-provisioning an account on first login. No setup
            # wizard runs while RemoteUserBackend is on - see `preStart` below for admins.
            PROXY_HEADER = "HTTP_X_AUTHENTIK_USERNAME";
            REMOTE_USER_AUTH = 1;
          };
        };

        systemd.services.tandoor-recipes = {
          # RemoteUserBackend only ever creates plain accounts, so pre-create (or promote) each
          # administrator as a superuser under their Authentik username - the first forward-auth
          # login then lands on it rather than a fresh account. Same username match paperless.nix
          # relies on for `PAPERLESS_ADMIN_USER`.
          preStart = lib.mkIf (administrators != [ ]) (
            lib.mkAfter ''
              ${config.services.tandoor-recipes.package}/bin/tandoor-recipes shell -c ${lib.escapeShellArg ''
                from django.contrib.auth.models import User
                for name in ${builtins.toJSON administrators}:
                    user, _ = User.objects.get_or_create(username=name)
                    user.is_staff = user.is_superuser = True
                    user.save()
              ''}
            ''
          );

          serviceConfig.EnvironmentFile = config.age.secrets."tandoor.env".path;
        };
      };

      secrets."tandoor.env".generator.script =
        { pkgs, ... }: ''printf 'SECRET_KEY=%s\n' "$(${pkgs.openssl}/bin/openssl rand -hex 32)"'';

      virtual-host = {
        inherit global port url;
        group = "Media";
        homepage.description = "Recipe manager & meal planner";
        host = host.name;
        icon = "tandoor-recipes.svg";
        label = "Tandoor";
        name = "tandoor";
        protected = true;
      };
    };
}

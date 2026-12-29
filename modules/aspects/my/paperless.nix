{ lib, ... }: {
  my.paperless =
    {
      administrators,
      global ? false,
    }:
    { host, ... }:
    let
      # The first administrator becomes PAPERLESS_ADMIN_USER below (see its own comment) - asserted
      # non-empty here so a misconfigured `administrators = [ ];` fails with a clear message instead
      # of `lib.head`'s own opaque "empty list" error deep in this aspect's settings.
      adminUser =
        assert lib.assertMsg (administrators != [ ]) "my.paperless: `administrators` must be non-empty.";
        lib.head administrators;
      # Authentik's forward-auth (`protected`) provider answers on its one `external_host` only, so
      # when `global` the bare name is the ONLY name, not an alias beside the host-scoped one (which
      # 500'd at the outpost). Same as docs.nix's `url`.
      host-url = "paperless.${host.name}.${host.domain}";
      url = if global then "paperless.${host.domain}" else host-url;
    in
    {
      # Owned by Paperless's own native NixOS service user/group (`paperless`, confirmed via
      # `config.services.paperless.user` and its default group of the same name) - zfs.nix's
      # generic `dataset`-attribute consumer chowns it once created, and `units` orders
      # `paperless-secret-key` after that. That one unit is `requiredBy` every other paperless-*
      # service (paperless-web/-consumer/-scheduler/-task-queue), so ordering just it after the
      # dataset transitively covers the rest - same reasoning as nextcloud.nix's own single
      # `nextcloud-setup` entry.
      dataset = {
        # Paperless's documents/thumbnails live in this dataset but its Postgres DB
        # (database.createLocally below, database name "paperless") doesn't - a files-only backup
        # would lose all tags/correspondents/search index without it, so `postgres` restores it
        # with these files, from the same instant (backup.nix).
        backup.restoreUnits = [
          "paperless-consumer"
          "paperless-scheduler"
          "paperless-task-queue"
          "paperless-web"
        ];

        group = "paperless";
        groupWritable = true;
        # Its own dataset, not shared over Samba: documents go in through Paperless itself. The
        # `documents` dataset next to it is the owner's personal file share (harmony.nix).
        name = "paperless";
        pool = "metalminds";
        postgres = "paperless";
        units = [ "paperless-secret-key" ];
        user = "paperless";
      };

      nixos = { config, ... }: {
        services = {
          # The host-scoped name was Paperless's only one before it went `global`; keep old links working.
          # 308 like nginx.nix's legacy-domain redirects, so a non-GET request keeps its method.
          # nginx.nix's legacy-domain twins only cover `url`, so the old name's own twin is listed here.
          nginx.virtualHosts = lib.optionalAttrs global (
            lib.genAttrs ([ host-url ] ++ lib.optional (host ? legacy-domain) "paperless.${host.name}.${host.legacy-domain.name}")
              (_: {
                enableACME = true;
                forceSSL = true;
                globalRedirect = url;
                redirectCode = 308;
              })
          );

          paperless = {
            enable = true;
            # Points dataDir straight at the mounted dataset (like immich.nix's mediaLocation) -
            # mediaDir/consumptionDir are left at their module defaults, which nest under this as
            # `dataDir/media` and `dataDir/consume`. The NixOS module creates those with tmpfiles
            # rules, which zfs.nix re-applies once the dataset is mounted (Paperless's startup check
            # fails if either is missing).
            dataDir = "/metalminds/paperless";
            database.createLocally = true;
            # Setting `domain` (rather than `configureNginx`, left at its default `false` since
            # nginx.nix already reverse-proxies every vhost) also sets `PAPERLESS_URL`, which
            # Paperless's own settings module uses to populate CSRF_TRUSTED_ORIGINS/ALLOWED_HOSTS/
            # CORS_ALLOWED_ORIGINS - but only for THIS one origin. That alone would break CSRF for
            # anyone reaching this vhost at any other origin (a future alias) - Django's CSRF check accepts
            # an Origin that doesn't match CSRF_TRUSTED_ORIGINS as long as it matches
            # `request.scheme + "://" + request.get_host()`, and `get_host()` already correctly
            # reflects whichever hostname was actually used (nginx forwards the real `Host` header
            # unchanged) - but `request.scheme` doesn't, since nginx proxy_passes to Paperless over
            # plain HTTP on loopback and nothing here has told Django that the ORIGINAL request was
            # HTTPS. `PAPERLESS_PROXY_SSL_HEADER` below fixes that generally (any current/future
            # alias), rather than enumerating every hostname into PAPERLESS_CSRF_TRUSTED_ORIGINS by
            # hand - same fix in spirit as nextcloud.nix's own `overwriteprotocol = "https";`.
            domain = url;
            passwordFile = config.age.secrets.paperless-admin-password.path;

            settings = {
              PAPERLESS_ADMIN_USER = adminUser;
              # Authentik is the only way in - nginx.nix's `protected` forward-auth mechanism (this
              # vhost's own `protected = true;` below) sets this exact header on every request that's
              # already passed its auth gate, and Paperless (via Django's RemoteUserMiddleware) trusts
              # it for both the classic Django views and the API the SPA frontend calls, skipping
              # Paperless's own login form entirely. Django's RemoteUserBackend auto-provisions a
              # brand-new, non-admin account for a header value that doesn't match an existing
              # username, so `PAPERLESS_ADMIN_USER` above has to be the exact same string as this
              # person's Authentik username for login to land on the pre-created superuser instead -
              # mirrors immich.nix's identical email-match requirement for its own OIDC login.
              PAPERLESS_ENABLE_HTTP_REMOTE_USER = true;
              PAPERLESS_ENABLE_HTTP_REMOTE_USER_API = true;
              PAPERLESS_HTTP_REMOTE_USER_HEADER_NAME = "HTTP_X_AUTHENTIK_USERNAME";

              # nginx's recommendedProxySettings (nginx.nix) already sends X-Forwarded-Proto: https
              # on every request - this just tells Django (Paperless's own SECURE_PROXY_SSL_HEADER)
              # to trust it, which is what makes `request.is_secure()`/`request.scheme` agree with
              # the browser's real HTTPS Origin. See the comment on `domain` above for why this
              # matters for anything beyond a single hardcoded hostname.
              PAPERLESS_PROXY_SSL_HEADER = [
                "HTTP_X_FORWARDED_PROTO"
                "https"
              ];
            };
          };
        };

        users.users = lib.genAttrs administrators (user: {
          extraGroups = [ "paperless" ];
        });
      };

      secrets.paperless-admin-password.generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -base64 24";

      virtual-host = {
        inherit global url;
        group = "Personal";
        homepage.description = "Document scanning & OCR archive";
        host = host.name;
        icon = "paperless-ngx.svg";
        label = "Paperless-ngx";
        name = "paperless";
        port = 28981;
        protected = true;
        # Paperless's frontend opens a WebSocket for live document-processing status updates -
        # without this, nginx's recommendedProxySettings clears the Connection header (see
        # nginx.nix's `proxyWebsockets` comment) and the upgrade is refused.
        websockets = true;
      };
    };
}

# OpenCloud - a TRIAL alongside Nextcloud (nextcloud.nix), on its own hostname, to see whether it can
# replace it: files, sync, share links and Collabora editing, signed in through Authentik. Nothing is
# migrated into it; Nextcloud stays the real one until this proves itself.
#
# State: OpenCloud has no database server. Its user directory (BoltDB), NATS key-value store, share
# metadata, search index and the files themselves (PosixFS - a plain tree, metadata in xattrs) all
# live under `stateDir`, put on this aspect's own dataset so they get the same atomic ZFS snapshot and
# offsite backup (backup.nix) as everything else, which those stores recover from like a power cut.
# So does its generated config (secrets and service IDs from `opencloud init`): the module writes that
# to /etc/opencloud, which isn't backed up, so `OC_CONFIG_DIR` moves it into the dataset and the
# Nix-managed `settings` files are linked in beside it (`opencloud-init-config` below).
#
# Sign-in: Authentik replaces OpenCloud's own IdP (`OC_EXCLUDE_RUN_SERVICES = "idp"`). OpenCloud's
# clients are PUBLIC OIDC clients (code flow + PKCE, no secret), hence `oidc.public` below. Accounts
# are created on first login, named by `preferred_username` as in Nextcloud, and their role comes from
# the Authentik `groups` claim. Only the web client is wired up: the desktop and mobile apps use
# their own fixed client IDs (`OpenCloudDesktop`, ...), each of which would need its own Authentik
# provider sharing one issuer - Authentik's "global" issuer mode, not set up here.
{
  my.opencloud =
    {
      global ? false,
    }:
    { host, ... }:
    let
      configDir = "${stateDir}/config";
      port = 9200;
      stateDir = "/metalminds/opencloud";
      url = "opencloud.${host.name}.${host.domain}";
      # The collaboration service's WOPI server, which Collabora calls back server-side - so
      # loopback, unlike the browser-facing URLs. Not OpenCloud's default 9300: Authentik's metrics
      # server binds [::]:9300, and whichever started first left the other crash-looping (Authentik,
      # for 16 hours after the 2026-12-28 reboot). OpenCloud's own collaboration ports are 9300,
      # 9301 (gRPC) and 9304 (debug).
      wopiPort = 9310;
    in
    {
      dataset = {
        group = "opencloud";
        name = "opencloud";
        pool = "metalminds";

        units = [
          "opencloud-init-config"
          "opencloud"
        ];

        user = "opencloud";
      };

      # Its services' internal APIs, gRPC and debug servers, all on its built-in defaults: 9100-9299,
      # plus the collaboration service's gRPC (9301), debug (9304) and WOPI (`wopiPort`) servers.
      listen-port =
        map
          (port: {
            inherit port;
            name = "opencloud";
          })
          (
            builtins.genList (i: 9100 + i) 200
            ++ [
              9301
              9304
              wopiPort
            ]
          );

      nixos =
        { config, pkgs, ... }:
        let
          authentik = "https://${config.services.authentik.nginx.host}";
          collabora = "https://collabora.${host.name}.${host.domain}";
        in
        {
          services = {
            collabora-online.settings = {
              # coolwsd only lets the WOPI host embed its editor by default, and here that's the
              # loopback collaboration service, not the page the editor sits in - so name that page,
              # or the browser blocks the iframe. Nextcloud needs none: its WOPI host IS its page.
              net.content_security_policy = "frame-ancestors https://${url};";

              storage.wopi.alias_groups.group = [
                {
                  host = {
                    "+content" = "http://127.0.0.1:${toString wopiPort}";
                    "@allow" = "true";
                  };
                }
              ];
            };

            opencloud = {
              inherit port stateDir;
              enable = true;
              # Rolling releases come every 3 weeks; production about every 6 months. Moving from
              # rolling back to production later counts as a downgrade, which OpenCloud refuses.
              package = pkgs.opencloud-production;

              environment = {
                # coolwsd listens on IPv4 loopback only - see collabora-online.nix's `net.proto`.
                COLLABORATION_APP_ADDR = "http://127.0.0.1:${toString config.services.collabora-online.port}";
                COLLABORATION_APP_INSECURE = "true";
                COLLABORATION_APP_NAME = "CollaboraOnline";
                COLLABORATION_APP_PRODUCT = "Collabora";
                # coolwsd doesn't sign its requests with proof keys in this setup.
                COLLABORATION_APP_PROOF_DISABLE = "true";
                COLLABORATION_HTTP_ADDR = "127.0.0.1:${toString wopiPort}";
                COLLABORATION_WOPI_SRC = "http://127.0.0.1:${toString wopiPort}";
                # Collabora, through the collaboration service (not started by default).
                OC_ADD_RUN_SERVICES = "collaboration";
                OC_CONFIG_DIR = configDir;
                OC_EXCLUDE_RUN_SERVICES = "idp";
                # nginx terminates TLS (virtual-host below).
                OC_INSECURE = "true";
                OC_OIDC_ISSUER = "${authentik}/application/o/opencloud/";
                PROXY_AUTOPROVISION_ACCOUNTS = "true";
                PROXY_CSP_CONFIG_FILE_LOCATION = "/etc/opencloud/csp.yaml";
                # Serve Authentik's discovery document at OpenCloud's own
                # /.well-known/openid-configuration, where its clients look first.
                PROXY_OIDC_REWRITE_WELLKNOWN = "true";
                PROXY_ROLE_ASSIGNMENT_DRIVER = "oidc";
                PROXY_ROLE_ASSIGNMENT_OIDC_CLAIM = "groups";
                PROXY_TLS = "false";
                PROXY_USER_CS3_CLAIM = "username";
                PROXY_USER_OIDC_CLAIM = "preferred_username";
                WEB_OIDC_CLIENT_ID = "opencloud";
                # `profile` carries `groups` in Authentik's default mapping (see authentik.nix's
                # `oidc-defaults`); `offline_access` gets a refresh token (`oidc.public`).
                WEB_OIDC_SCOPE = "openid profile email offline_access";
              };

              settings = {
                # The proxy's stock policy, plus Authentik (the web client calls its token and
                # userinfo endpoints from the browser) and Collabora (embedded in an iframe).
                csp.directives = {
                  child-src = [ "'self'" ];

                  connect-src = [
                    "'self'"
                    "blob:"
                    authentik
                    "https://raw.githubusercontent.com/opencloud-eu/awesome-apps/"
                    "https://update.opencloud.eu/"
                  ];

                  default-src = [ "'none'" ];
                  font-src = [ "'self'" ];
                  frame-ancestors = [ "'self'" ];

                  frame-src = [
                    "'self'"
                    "blob:"
                    authentik
                    collabora
                  ];

                  img-src = [
                    "'self'"
                    "data:"
                    "blob:"
                    "https://raw.githubusercontent.com/opencloud-eu/awesome-apps/"
                  ];

                  manifest-src = [ "'self'" ];
                  media-src = [ "'self'" ];

                  object-src = [
                    "'self'"
                    "blob:"
                  ];

                  script-src = [
                    "'self'"
                    "'unsafe-inline'"
                  ];

                  style-src = [
                    "'self'"
                    "'unsafe-inline'"
                  ];
                };

                # Authentik's `admin` and `user` groups (authentik.nix). The first match wins, so
                # `admin` comes first: admins are in both.
                proxy.role_assignment.oidc_role_mapper.role_mapping = [
                  {
                    claim_value = "admin";
                    role_name = "admin";
                  }
                  {
                    claim_value = "user";
                    role_name = "user";
                  }
                ];
              };

              url = "https://${url}";
            };
          };

          systemd.services = {
            # The module only orders init before the server; make the server wait for it.
            opencloud = {
              after = [ "opencloud-init-config.service" ];
              requires = [ "opencloud-init-config.service" ];
            };

            opencloud-init-config = {
              # Link the Nix-managed `settings` files (/etc/opencloud) into the config directory
              # OpenCloud actually reads, beside the `opencloud.yaml` the module's own script then
              # generates there once. Old links go first, so a file dropped from `settings` doesn't
              # linger.
              preStart = ''
                mkdir -p ${configDir}
                find ${configDir} -maxdepth 1 -type l -delete
                for f in /etc/opencloud/*.yaml; do
                  ln -s "$f" ${configDir}/
                done
              '';

              # The dataset root, not `configDir`: systemd refuses to start a unit whose ReadWritePaths
              # entry doesn't exist yet, which `configDir` doesn't on the first run.
              serviceConfig.ReadWritePaths = [ stateDir ];
            };
          };
        };

      virtual-host = {
        inherit global port;
        host = host.name;
        icon = "opencloud.svg";
        label = "OpenCloud";
        # Uploads go up in TUS chunks, but a single large file through WebDAV doesn't.
        maxBodySize = "50000M";
        name = "opencloud";

        # No `group` (and no `homepage` tile) during the trial: that keeps the Authentik application
        # bound to `admin` only (authentik.nix's `binding-entries-for`).
        oidc = {
          public = true;

          # The web client's routes (OpenCloud's own Authentik guide).
          redirect-paths = [
            "/"
            "/oidc-callback.html"
            "/oidc-silent-redirect.html"
          ];
        };

        websockets = true;
      };
    };
}

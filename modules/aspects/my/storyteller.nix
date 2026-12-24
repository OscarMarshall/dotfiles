{
  my.storyteller =
    {
      global ? false,
    }:
    { host, ... }:
    let
      port = 8001;

      # Like authentik.nix's own `url` (and unlike every other service's `global`, which merely adds
      # an ALIAS alongside the host-scoped name - see virtual-host.nix), `global` here SWITCHES the
      # served hostname rather than adding to it. Storyteller pins its session cookie's `Domain` to
      # whatever hostname `AUTH_URL` names (see `AUTH_URL` below), and
      # `storyteller.${host.name}.${host.domain}` is NOT a subdomain of `storyteller.${host.domain}` -
      # so a browser on the name AUTH_URL doesn't cover would reject the session cookie and silently
      # loop back to the login page. One name has to be canonical; serving the other would just be a
      # trap.
      url = if global then "storyteller.${host.domain}" else "storyteller.${host.name}.${host.domain}";
    in
    {
      dataset = [
        {
          # Readalouds generated from `books` - regenerable, so not snapshotted either.
          autoSnapshot = false;
          name = "storyteller";
          pool = "metalminds";
          units = [ "podman-storyteller" ];
        }
        {
          # The shared `/books` library (bookshelf.nix's own `books` dataset entry, which owns
          # this dataset overall - `samba`/`guestAccess` deliberately NOT duplicated here, since
          # those are bookshelf.nix's concern and samba.nix's own consumer filters the raw
          # `dataset` list for `samba = true` entries before its own separate dedup, so leaving
          # them off here doesn't affect the Samba share either way). `user`/`group` ARE repeated
          # here verbatim rather than left unset, because THOSE are what zfs.nix's own
          # `ensureDatasetService` reads when it flattens/dedupes every contributor's entries by
          # `zfs-dataset-<pool>-<name>` name alone (`lib.listToAttrs`, last-entry-wins): an entry
          # missing `user`/`group` here could win that dedup and silently drop the chown Bookshelf
          # relies on. Storyteller reads (and, per its own auto-import docs, writes metadata back
          # into) this library from its own mount below - see the `PUID`/`PGID` comment there for
          # why no further `aclUsers` grant is needed on top of this.
          group = "readarr";
          name = "books";
          pool = "metalminds";
          units = [ "podman-storyteller" ];
          user = "readarr";
        }
      ];

      nixos =
        { config, pkgs, ... }:
        let
          # Storyteller's declarative config (`STORYTELLER_CONFIG`, read by `loadConfigFile` in
          # applications/web/src/database/settings.ts). Every key here OVERRIDES the same setting in
          # its database and is locked in its Settings UI, so the login setup follows this file -
          # and `host.domain` - instead of whatever was last typed into that UI (the issuer kept
          # pointing at the old domain after the move to silverlight.nexus, and with password login
          # off that locked everyone out). Settings left out keep their database values.
          # `<key>_file` reads a key's value from a file, so the client secret stays out of the
          # Nix store; the mounted secret below backs it.
          configFile = pkgs.writeText "storyteller-config.json" (
            builtins.toJSON {
              authProviders = [
                {
                  # New Authentik users (Authentik's app bindings already limit who) get an account.
                  allowRegistration = true;
                  clientId = "storyteller";
                  clientSecret_file = "/run/secrets/storyteller-oidc-client-secret";

                  # Storyteller permissions per Authentik group (the `groups` claim) - as set in its
                  # Settings UI before this file took over.
                  groupPermissions = {
                    admin = [
                      "bookCreate"
                      "bookRead"
                      "bookProcess"
                      "bookDownload"
                      "bookList"
                      "bookDelete"
                      "bookUpdate"
                      "collectionCreate"
                      "inviteList"
                      "inviteDelete"
                      "userCreate"
                      "userList"
                      "userRead"
                      "userDelete"
                      "userUpdate"
                      "userPasswordReset"
                      "settingsUpdate"
                    ];

                    user = [
                      "bookRead"
                      "bookDownload"
                      "bookList"
                    ];
                  };

                  issuer = "https://${config.services.authentik.nginx.host}/application/o/storyteller/";
                  kind = "custom";
                  # Also the provider id in its callback URL - see the `oidc` field below.
                  name = "Authentik";
                  type = "oidc";
                }
              ];

              # SSO only. If Authentik is unreachable, the way back in is removing this line and
              # switching, not editing the database (this file would override that).
              disablePasswordLogin = true;
            }
          );
        in
        {
          # Storyteller's `PUID`/`PGID` below (and the `books` dataset entry above) assume
          # bookshelf.nix's shared `readarr` user/group is also declared on this host. Without this,
          # `config.users.users.readarr.uid`/`config.users.groups.readarr.gid` below would fail
          # evaluation with a bare "attribute 'readarr' missing" - this turns that into an actionable
          # message instead. NixOS resolves `config.assertions` before forcing the rest of
          # `config.system.build.toplevel`, so a failing assertion here pre-empts that crash rather
          # than racing it.
          assertions = [
            {
              assertion = config.users.users ? readarr && config.users.groups ? readarr;
              message = "my.storyteller mounts the shared /library dataset and runs its container as bookshelf.nix's `readarr` user (PUID/PGID) - enable `my.bookshelf` (or otherwise declare a `readarr` user/group) on this host too.";
            }
          ];

          # Authentik's tile (`oidc.launch-path` below) opens this page, which signs straight in.
          # Storyteller has no URL that starts its OIDC login: its login page signs in through a
          # server action, and Auth.js's GET `/signin/<provider>` just redirects back to that page
          # (`pages.signIn`). Auth.js's own POST sign-in still works, though: it wants only the
          # CSRF token from `/csrf` (which also sets the matching cookie), then answers with a
          # redirect to Authentik - exactly what Auth.js's built-in sign-in page does.
          services.nginx.virtualHosts.${url}.locations."= /authentik-login" = {
            alias = pkgs.writeText "storyteller-authentik-login.html" ''
              <!DOCTYPE html>
              <html>
                <head>
                  <meta charset="utf-8">
                  <title>Signing in to Storyteller…</title>
                </head>
                <body>
                  <form id="signin" method="POST" action="/api/v2/auth/signin/authentik">
                    <input type="hidden" name="csrfToken">
                    <input type="hidden" name="callbackUrl" value="/">
                  </form>
                  <p>Signing in… If nothing happens, <a href="/login">go to the login page</a>.</p>
                  <script>
                    fetch("/api/v2/auth/csrf", { credentials: "same-origin" })
                      .then((response) => response.json())
                      .then(({ csrfToken }) => {
                        const form = document.getElementById("signin");
                        form.csrfToken.value = csrfToken;
                        form.submit();
                      })
                      .catch(() => location.replace("/login"));
                  </script>
                </body>
              </html>
            '';

            extraConfig = "default_type text/html;";
          };

          virtualisation.oci-containers.containers.storyteller = {
            environment = {
              # Storyteller's Auth.js base URL: its own origin plus Auth.js's `basePath`. Required for
              # OAuth/OIDC login, and what its session cookie's `Domain` is pinned to - see `url`
              # above for why that forces a single canonical hostname.
              AUTH_URL = "https://${url}/api/v2/auth";
              # Storyteller drops root to a baked-in `storyteller` user (uid/gid 1000) by default,
              # and its entrypoint only ever chowns its OWN `/data` volume to match `PUID`/`PGID` -
              # never any other mounted volume (per its self-hosting docs' own "Permission
              # management" section), so the shared `/library` mount below is only readable/writable
              # if `PUID`/`PGID` already resolve to a uid/gid that has access to it on the HOST. This
              # points them at bookshelf.nix's own shared `readarr` user/group instead of leaving the
              # default 1000:1000 - the same identity Bookshelf itself runs as (see its own
              # `PUID`/`PGID` comment), which the `books` dataset entry above is chowned to.
              PGID = toString config.users.groups.readarr.gid;
              PUID = toString config.users.users.readarr.uid;
              STORYTELLER_CONFIG = "/etc/storyteller/config.json";
            };

            environmentFiles = [ config.age.secrets."storyteller.env".path ];
            # Next.js's own on-disk cache (`/app/.next/standalone/applications/web/.next/cache`,
            # image-optimization output included) is baked into the image layer, owned by the
            # baked-in `storyteller` user (uid/gid 1000) at build time - and unlike `/data` above,
            # this ISN'T a volume the entrypoint chowns to `PUID`/`PGID` (see the `PUID`/`PGID`
            # comment above), so the process ends up running as `readarr` (uid 31000) against a
            # directory it was never given access to. Podman creates a fresh, empty tmpfs there
            # instead, entirely bypassing the image's baked-in ownership. `mode=1777` (world-
            # writable, sticky) rather than pinning `uid=`/`gid=` to `readarr` - despite those
            # being valid plain tmpfs mount options per mount(8), podman 5.8's own `--tmpfs`/
            # `--mount type=tmpfs` option parser (confirmed on harmony) rejects both with "unknown
            # mount option", so this is the only way left to make it writable by whatever uid the
            # container ends up running as. Losing this on container restart is fine; it's a
            # rebuildable cache, not the app's actual state. `size=512m` caps it well above what a
            # book-cover/audiobook image cache needs, so a pathological cache blowup can't eat into
            # host RAM unbounded; `noexec`/`nosuid`/`nodev` harden it since Next.js only ever reads
            # and writes cached image files there, never executes or device-mounts anything from it.
            extraOptions = [ "--tmpfs=/app/.next/standalone/applications/web/.next/cache:mode=1777,size=512m,noexec,nosuid,nodev" ];
            # The v3 beta line, not `latest` (still v2.14.x): v3 adds API tokens, which OPDS readers
            # such as KOReader need to sign in now that password login is off (v2's OPDS took only a
            # password). renovate.json's Storyteller rule follows newer `web-v3.*` tags, betas
            # included, and leaves them for a human to merge. v3's database migrations are one-way:
            # going back to v2 means restoring `/metalminds/storyteller` from a backup.
            image = "registry.gitlab.com/storyteller-platform/storyteller:web-v3.0.0-beta.70@sha256:31b68fd37656ba053e8612cc8f3730f4faec40b871afa1d23fc23d55caeb782f";

            ports =
              let
                port' = toString port;
              in
              [ "127.0.0.1:${port'}:${port'}" ];

            volumes = [
              "/metalminds/storyteller:/data"
              # The shared books library (bookshelf.nix's `/books`), mounted where Storyteller's own
              # docs say its auto-import watcher expects it. Readable/writable without a separate
              # `aclUsers` grant thanks to the `dataset`/`PUID`/`PGID` comments above - Storyteller
              # writes metadata changes back into these files, so this deliberately isn't `:ro`. The
              # watched folder itself was pointed at `/library` by hand in Storyteller's own Settings
              # UI (the config file above could declare it as an `importRules` entry instead).
              "/metalminds/books:/library"
              "${configFile}:/etc/storyteller/config.json:ro"
              "${config.age.secrets.storyteller-oidc-client-secret.path}:/run/secrets/storyteller-oidc-client-secret:ro"
            ];
          };
        };

      secrets = { secrets, ... }: {
        # Both sides of the OIDC handshake: Authentik's, via a Terraform `variable`
        # (modules/terranix.nix's two modes), and Storyteller's, mounted into its container for the
        # config file's `clientSecret_file`. Owned by `readarr`, the user Storyteller runs as
        # (`PUID`).
        storyteller-oidc-client-secret = {
          generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 32";
          owner = "readarr";
          settings.terraform = "variable";
        };

        storyteller-secret-key = {
          generator.script = "alnum";
          intermediary = true;
        };

        "storyteller.env".generator = {
          dependencies = { inherit (secrets) storyteller-secret-key; };

          script =
            {
              lib,
              decrypt,
              deps,
              ...
            }:
            ''
              # No quotes around %s (unlike an `EnvironmentFile=`-consumed secret would use) - this
              # file is consumed via `environmentFiles` on an oci-containers container, i.e.
              # podman's own `--env-file`, which (unlike systemd's `EnvironmentFile=`, native
              # services' equivalent) does NOT strip surrounding quote characters - a quoted value
              # here would become part of STORYTELLER_SECRET_KEY literally.
              printf 'STORYTELLER_SECRET_KEY=%s\n' "$(
                ${decrypt} ${lib.escapeShellArg deps.storyteller-secret-key.file}
              )"
            '';
        };
      };

      virtual-host = {
        inherit global port url;
        group = "Media";
        homepage.description = "Read-aloud book alignment";
        host = host.name;
        # No dashboard-icons entry for this app - its own upstream logo instead.
        icon = "https://gitlab.com/storyteller-platform/storyteller/-/raw/main/applications/docs/static/img/Storyteller_Logo.png";
        label = "Storyteller";
        name = "storyteller";

        # Deliberately NOT `protected`: Storyteller does its own OIDC login against Authentik via
        # the `oidc` field below, so forward-auth on top would mean logging in twice (once at the
        # outpost, again at Storyteller's own login page) and would break its mobile/OPDS clients,
        # which have no browser session to carry an Authentik cookie.
        #
        # Storyteller is an Auth.js (NextAuth) app mounted at `/api/v2/auth` (`basePath` in
        # applications/web/src/auth/auth.ts), so its callback route is
        # `${AUTH_URL}/callback/${provider-id}`. For a CUSTOM provider that id is derived from the
        # provider's display name - lowercased, spaces to dashes, non-alphanumerics stripped
        # (`customProviderId`, same file) - so the provider's `name` in the config file above MUST
        # stay "Authentik" for this registered URI to match.
        oidc = {
          client-secret = "storyteller-oidc-client-secret";
          # Served by nginx (`nixos` above), not Storyteller - it starts Storyteller's Authentik login.
          launch-path = "/authentik-login";
          redirect-paths = [ "/api/v2/auth/callback/authentik" ];
        };
      };
    };
}

{ lib, ... }: {
  # BookOrbit - a reading server for ebooks, comics/manga and audiobooks, chosen for its Kobo and
  # KOReader support: native Kobo sync (EPUBs only) and its own KOReader plugin (in-chapter progress
  # and two-way highlights), plus OPDS. Runs from nixpkgs' `services.bookorbit` module.
  #
  # Libraries are added in BookOrbit's own UI, from two folders:
  #   - /metalminds/comics - its own library for comics and manga, shared over Samba to drop files
  #     into (Kobo sync skips CBZ/CBR, so these reach the Kobo through KOReader's plugin or OPDS).
  #   - /metalminds/books - Bookshelf's ebook/audiobook library (bookshelf.nix), read-only here:
  #     Bookshelf owns those files, so BookOrbit should never rewrite them. Mark that library
  #     "Read-only" in BookOrbit too, so it doesn't try.
  my.bookorbit =
    {
      administrators ? [ ],
      global ? false,
    }:
    { host, ... }:
    let
      booksDir = "/metalminds/books";
      # 3000, the module's default, is Headplane's.
      port = 3001;
      stateDir = "/metalminds/bookorbit";
      # BookOrbit builds the URLs it hands to devices (Kobo's api_endpoint, the KOReader plugin's
      # preconfigured server) from `APP_URL`, so one name has to be canonical: the bare global one
      # when there is one.
      url = if global then "bookorbit.${host.domain}" else "bookorbit.${host.name}.${host.domain}";
    in
    {
      dataset = [
        {
          # App state: covers, the Book Dock import folder, caches. Its Postgres database (the
          # module's `createDatabaseLocally`, owned by a same-named role) lives in the shared
          # cluster, so `postgres` restores it with these files, from the same instant (backup.nix).
          # The KEPUB copies of every book sent to a Kobo, and other converted downloads: BookOrbit
          # regenerates both, so they live on the NVMe, out of snapshots and the offsite backup. Its
          # path checks refuse a symlinked cache folder, but accept this bind mount.
          cache = [
            ".delivery-cache"
            ".kepub-cache"
          ];

          group = "bookorbit";
          name = "bookorbit";
          pool = "metalminds";
          postgres = "bookorbit";

          units = [
            "bookorbit"
            "bookorbit-migrate"
          ];

          user = "bookorbit";
        }
        {
          # Downloadable, non-personal data, like `books`: no snapshots or offsite backup.
          autoSnapshot = false;
          group = "bookorbit";
          # Samba writers (administrators, via the `bookorbit` group below) add comics here.
          groupWritable = true;
          name = "comics";
          pool = "metalminds";
          samba = true;
          units = [ "bookorbit" ];
          user = "bookorbit";
        }
      ];

      nixos = { config, pkgs, ... }: {
        services.bookorbit = {
          enable = true;

          environment = {
            APP_DATA_PATH = stateDir;
            APP_URL = "https://${url}";
            # Audiobook probing and transcoding. The package doesn't put ffmpeg on its PATH.
            FFMPEG_PATH = lib.getExe' pkgs.ffmpeg-headless "ffmpeg";
            FFPROBE_PATH = lib.getExe' pkgs.ffmpeg-headless "ffprobe";
            # Only nginx reaches it, on loopback (BookOrbit's default TRUST_PROXY trusts that).
            HOST = "127.0.0.1";
            # The folder picker for adding libraries starts here, not at `/`.
            LIBRARY_BROWSE_ROOT = "/metalminds";
            PORT = port;
          };

          environmentFile = config.age.secrets."bookorbit.env".path;
        };

        systemd.services.bookorbit.serviceConfig = {
          # Bookshelf's library: readable (its files are world-readable), never writable from here.
          ReadOnlyPaths = [ booksDir ];
          # The module's 0077 would leave files BookOrbit moves into the comics library (Book Dock
          # imports) unreadable to the Samba users in its group. 0027 lets them read; zfs.nix's
          # `groupWritable` gives them write on the next activation.
          UMask = lib.mkForce "0027";
        };

        users.users = lib.genAttrs administrators (_: {
          extraGroups = [ "bookorbit" ];
        });
      };

      secrets = {
        # Authentik's side comes from Terraform (`oidc` below). BookOrbit keeps its OIDC settings
        # in its database, so this value is pasted into its Settings > OIDC / SSO page once - read
        # it on harmony with `sudo cat /run/agenix/bookorbit-oidc-client-secret`.
        bookorbit-oidc-client-secret = {
          generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 32";
          settings.terraform = "variable";
        };

        # Read through systemd's `EnvironmentFile=`. The encryption keys must be 64 hex characters
        # (32 bytes); without them BookOrbit stores email, AI, book-request and migration
        # credentials unencrypted. SETUP_BOOTSTRAP_TOKEN is required in production and is asked
        # for once, by the first-run setup page that creates the admin account.
        "bookorbit.env".generator.script =
          { pkgs, ... }:
          let
            hex = "$(${pkgs.openssl}/bin/openssl rand -hex 32)";
          in
          ''
            printf '%s\n' \
              "JWT_SECRET=${hex}" \
              "SETUP_BOOTSTRAP_TOKEN=${hex}" \
              "AI_ENCRYPTION_KEY=${hex}" \
              "BOOK_REQUEST_ENCRYPTION_KEY=${hex}" \
              "EMAIL_ENCRYPTION_KEY=${hex}" \
              "MIGRATION_ENCRYPTION_KEY=${hex}"
          '';
      };

      virtual-host = {
        inherit global port url;
        group = "Media";
        homepage.description = "Ebook, comic & audiobook library with Kobo/KOReader sync";
        host = host.name;
        # No dashboard-icons entry; its own square PWA icon (the SVG has fixed width/height).
        icon = "https://raw.githubusercontent.com/bookorbit/bookorbit/main/client/public/pwa-512x512.png";
        label = "BookOrbit";
        # Book and audiobook uploads.
        maxBodySize = "2000M";
        name = "bookorbit";

        # Native OIDC, not `protected`: forward-auth would mean logging in twice, and would lock out
        # Kobo, KOReader and OPDS clients, which have no browser session. The browser login returns
        # to `/oauth2-callback` on whichever origin it started from.
        oidc = {
          client-secret = "bookorbit-oidc-client-secret";
          redirect-paths = [ "/oauth2-callback" ];
        };

        # Live library/scan updates.
        websockets = true;
      };
    };
}

{ lib, inputs, ... }: {
  my.romm =
    {
      administrators ? [ ],
      global ? false,
    }:
    { host, ... }:
    let
      dataDir = "/metalminds/romm";
      igirDir = "${dataDir}/igir";

      # Like storyteller.nix's own `url`, `global` SWITCHES the served hostname rather than adding an
      # alias next to it. RomM takes exactly one `OIDC_REDIRECT_URI` (below), and its OIDC state
      # lives in a session cookie scoped to whichever host started the login - so a login begun on
      # the other name would come back to this one without that cookie and fail the state check.
      # One name has to be canonical.
      url = if global then "romm.${host.domain}" else "romm.${host.name}.${host.domain}";
    in
    {
      # One dataset for everything RomM keeps - the ROM library itself (`library/`, a path upstream
      # fixes under `services.romm.dataDir`) next to its own state (`assets/` holds uploaded saves
      # and save states, `config/`, `resources/` for fetched artwork, and the auth secret the module
      # generates on first start). Shared over Samba so ROMs can be dropped straight into `library/`
      # - see the tmpfiles override below for why that needs group write.
      dataset = {
        # RomM's Postgres DB (database.createLocally, default "romm") lives outside the dataset, so
        # `postgres` restores it with these files, from the same instant (backup.nix). `library/`
        # and `cache/` are
        # excluded: ROMs are bulky and re-obtainable, and `cache/` is just regenerated download
        # archives - everything irreplaceable (saves, states, the DB) still goes offsite.
        # `igir/` too: its inbox is ROMs on their way into `library/`, its DATs are downloads. And
        # `tmp/`: half-finished uploads, staged there by `ROMM_TMP_PATH` below.
        backup.exclude = [
          "${dataDir}/cache"
          "${dataDir}/library"
          "${dataDir}/tmp"
          igirDir
        ];

        group = "romm";
        groupWritable = true;
        name = "romm";
        pool = "metalminds";
        postgres = "romm";
        samba = true;

        units = [
          "romm"
          "romm-igir"
          "romm-scan-worker"
          "romm-scheduler"
          "romm-streaming-worker"
          "romm-watcher"
          "romm-worker"
        ];

        user = "romm";
      };

      nixos = { config, pkgs, ... }: {
        # rom-converto, which RomM runs from PATH (the module's includes /run/current-system/sw/bin):
        # the same static musl build of the same release that upstream's image fetches (the
        # `rom-converto-fetch` stage of RomM 5.4.1's docker/Dockerfile). Not in nixpkgs.
        environment.systemPackages = [
          (pkgs.runCommand "rom-converto-0.23.2"
            {
              src = pkgs.fetchurl {
                hash = "sha256-c07Mz6d9QlwB3DumISYTicHCPSPw5da44zRv2hh51oc=";
                url = "https://github.com/DevYukine/rom-converto/releases/download/v0.23.2/rom-converto-cli-linux-x64-musl";
              };

              meta.mainProgram = "rom-converto";
            }
            ''
              install -Dm755 $src $out/bin/rom-converto
            ''
          )
        ];

        services = {
          # The module's `/` location sets its own `add_header`s (cache control, the emulator's
          # cross-origin isolation), and nginx then drops every inherited one there - nginx.nix's
          # site-wide security headers included (the build's gixy check refuses that). Restored
          # here, but with `SAMEORIGIN` rather than nginx.nix's `DENY`: RomM frames its own pages
          # (the EasyRPG player, the text viewer).
          nginx.virtualHosts.${url}.locations."/".extraConfig = ''
            add_header Strict-Transport-Security $hsts_header;
            add_header Referrer-Policy origin-when-cross-origin;
            add_header X-Frame-Options SAMEORIGIN;
            add_header X-Content-Type-Options nosniff;
          '';

          romm = {
            inherit dataDir;
            enable = true;

            # Parts of nixpkgs' romm that don't build at this nixpkgs; drop each override once
            # nixpkgs' own romm builds again:
            # - RomM 5.4.1's frontend requires Node 24 (`engines` in package.json), and npm refuses
            #   to install its dependencies under nixpkgs' default Node 26.
            # - The fastapi and sqlalchemy OpenTelemetry instrumentations fail their own tests here
            #   (span counts, sqlcommenter output). RomM only uses them for optional tracing, so
            #   skip those tests in RomM's Python alone rather than in every package set.
            package = pkgs.romm.override {
              buildNpmPackage = args: pkgs.buildNpmPackage (args // { nodejs = pkgs.nodejs_24; });

              python3 = pkgs.python3.override {
                packageOverrides =
                  _: super:
                  lib.genAttrs [ "opentelemetry-instrumentation-fastapi" "opentelemetry-instrumentation-sqlalchemy" ] (
                    name: super.${name}.overridePythonAttrs { doCheck = false; }
                  );
              };
            };

            environmentFile = config.age.secrets."romm.env".path;

            extraEnvironment = {
              # Authentik is the only way in, same as immich.nix: no local password form, no
              # first-run wizard (whose only job is creating a local admin), and the login page
              # bounces straight to Authentik. Roles come from the `groups` claim Authentik's default
              # `profile` scope already emits (see authentik.nix's `oidc-defaults`) - its `admin`
              # group becomes a RomM admin, `user` a regular account. Authentik's own application
              # bindings already keep everyone else out before RomM ever sees them.
              DISABLE_SETUP_WIZARD = "true";
              DISABLE_USERPASS_LOGIN = "true";
              # Metadata sources that need no account. IGDB/ScreenScraper/SteamGridDB/RetroAchievements
              # all need personal credentials - add them to `romm.env` below if wanted.
              ENABLE_SCHEDULED_UPDATE_LAUNCHBOX_METADATA = "true";
              HASHEOUS_API_ENABLED = "true";
              HLTB_API_ENABLED = "true";
              LAUNCHBOX_API_ENABLED = "true";
              OIDC_AUTOLOGIN = "true";
              OIDC_CLAIM_ROLES = "groups";
              OIDC_CLIENT_ID = "romm";
              OIDC_ENABLED = "true";
              OIDC_PROVIDER = "Authentik";
              OIDC_REDIRECT_URI = "https://${url}/api/oauth/openid";
              OIDC_ROLE_ADMIN = "admin";
              OIDC_ROLE_VIEWER = "user";
              OIDC_SERVER_APPLICATION_URL = "https://${config.services.authentik.nginx.host}/application/o/romm/";
              PLAYMATCH_API_ENABLED = "true";
              # RomM keeps its download caches (converted files, multi-file zips) under
              # `$ROMM_TMP_PATH/cache` (default `/tmp/romm/cache`) and hands nginx `/cache/...` to
              # serve - which the module aliases to `''${dataDir}/cache/`. Left at the default, that
              # cache sat in the services' PrivateTmp, where nginx never finds it. Also moves upload
              # staging from `resources/tmp/` to `tmp/`.
              ROMM_TMP_PATH = dataDir;
              # Lets clients ask for a download in another format (`?format=`), converted on the fly
              # by rom-converto (below). Also turns on reading title IDs/serials with it during
              # scans. Download conversion itself is the `download_conversion_enabled` toggle on
              # RomM's admin "Conversion settings" page (config.yml, which that page writes - so not
              # set from here). Converting the library in place stays off as long as no platform
              # there has a library format.
              ROM_CONVERTO_ENABLED = "true";
            };

            # Served under nginx.nix's own vhost for `url`: the module fills in its root/locations
            # (frontend, API proxy, X-Accel ROM downloads), nginx.nix adds TLS - same split as
            # nextcloud.nix. Also what the module derives ROMM_BASE_URL and the secure session
            # cookie from.
            nginx.virtualHost = url;
            # The module defaults to 8080, which headscale.nix already binds on loopback - whichever
            # starts first wins, and at boot that was RomM, leaving headscale (the tailnet's control
            # plane) crash-looping on "address already in use".
            port = 8085;
          };
        };

        systemd = {
          services = {
            # The module's tmpfiles rules run at boot before the pool is imported, so on a fresh dataset
            # its subdirectories don't exist yet - and the watcher fails outright without `library/`.
            # Recreate them as RomM itself, after zfs.nix has created and chowned the dataset (`units`
            # above).
            romm.preStart = lib.mkBefore ''
              mkdir -p ${dataDir}/{assets,cache,config,library,resources}
              # Group-writable (and setgid, so what's dropped in stays in the `romm` group) for Samba
              # writers: RomM's own umask would leave them read-only until zfs.nix's `chmod g+rwX`
              # next runs, at boot.
              mkdir -p -m 2770 ${igirDir}/{dats,inbox}
            '';

            # RomM's Igir recipe (docs.romm.app, Tools/Igir-Collection-Manager): drop ROMs into
            # `igir/inbox/` and No-Intro/Redump DATs (the .dat files or their zips) into `igir/dats/`,
            # both over the Samba share, then `sudo systemctl start romm-igir`. Every ROM whose
            # checksum matches a retail DAT entry is renamed, extracted and moved into
            # `library/roms/<RomM platform>/`, where RomM's watcher picks it up; the rest stay in the
            # inbox. A CSV of what matched and what's missing lands in `igir/reports/`. Started by
            # hand, not on a path unit: a ROM still being copied in over Samba would fail its checksum
            # and be left behind, with nothing to trigger a second look.
            romm-igir = {
              description = "Sort verified ROMs from the Igir inbox into RomM's library";
              path = [ pkgs.igir ];

              script = ''
                mkdir -p ${igirDir}/{dats,inbox,reports,tmp}

                if [ -z "$(find ${igirDir}/dats -type f -print -quit)" ]; then
                  echo "No DAT files in ${igirDir}/dats - add No-Intro/Redump DATs there first." >&2
                  exit 1
                fi

                # igir fails outright on an empty input directory.
                if [ -z "$(find ${igirDir}/inbox -type f -print -quit)" ]; then
                  echo "Nothing in ${igirDir}/inbox to sort."
                  exit 0
                fi

                igir move extract test report \
                  --dat ${igirDir}/dats/ \
                  --input ${igirDir}/inbox/ \
                  --output '${dataDir}/library/roms/{romm}/' \
                  --input-checksum-quick false \
                  --input-checksum-min CRC32 \
                  --input-checksum-max SHA256 \
                  --only-retail \
                  --report-output '${igirDir}/reports/igir_%YYYY-%MM-%DDT%HH:%mm:%ss.csv' \
                  --temp-dir ${igirDir}/tmp \
                  --cache-path "$CACHE_DIRECTORY/igir.cache"
              '';

              serviceConfig = {
                # Samba makes the folders it creates 0755 and owned by whoever dropped them, so as
                # plain `romm` igir could copy a ROM out of a dropped folder but never delete it -
                # leaving every sorted ROM in the inbox too. Still confined to the dataset by
                # `ProtectSystem`/`ReadWritePaths` below.
                AmbientCapabilities = "CAP_DAC_OVERRIDE";
                CacheDirectory = "romm-igir";
                CapabilityBoundingSet = "CAP_DAC_OVERRIDE";
                Group = "romm";
                IOSchedulingClass = "idle";
                Nice = 19;
                PrivateTmp = true;
                ProtectHome = true;
                ProtectSystem = "strict";
                ReadWritePaths = [ dataDir ];
                Type = "oneshot";
                # Group-writable, like the rest of the dataset, so Samba writers can still rename or
                # delete what it sorts.
                UMask = "0002";
                User = "romm";
              };
            };
          };

          # The module pins `library/` to 0750, which leaves Samba writers (administrators, via the
          # `romm` group below) read-only - zfs.nix's own `chmod g+rwX` would be undone by tmpfiles
          # on the next activation.
          tmpfiles.settings."10-romm"."${dataDir}/library".d.mode = lib.mkForce "0770";
        };

        users.users = lib.genAttrs administrators (user: {
          extraGroups = [ "romm" ];
        });
      };

      secrets = { secrets, ... }: {
        # Read by RomM through `romm.env` below, and by Terraform for Authentik's side.
        romm-oidc-client-secret = {
          generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 32";
          settings.terraform = "variable";
        };

        "romm.env".generator = {
          dependencies = { inherit (secrets) romm-oidc-client-secret; };

          script =
            {
              lib,
              decrypt,
              deps,
              ...
            }:
            ''
              printf 'OIDC_CLIENT_SECRET=%s\n' "$(
                ${decrypt} ${lib.escapeShellArg deps.romm-oidc-client-secret.file}
              )"
            '';
        };
      };

      virtual-host = {
        inherit global url;
        group = "Media";
        homepage.description = "Retro game library & in-browser emulation";
        host = host.name;
        icon = "romm.svg";
        label = "RomM";
        name = "romm";

        # Native OIDC (no `protected`) - forward-auth on top would mean logging in twice and would
        # break RomM's companion apps, which hold API tokens rather than a browser session.
        # `email-verified`: RomM refuses any login whose `email_verified` claim is false, which
        # Authentik's stock email mapping always sends - see authentik.nix.
        oidc = {
          client-secret = "romm-oidc-client-secret";
          email-verified = true;
          redirect-paths = [ "/api/oauth/openid" ];
        };

        # RomM sets its own Secure/SameSite=Lax session cookie. nginx.nix's blanket rewrite would
        # append SameSite=strict on top, and a strict cookie isn't sent on the cross-site redirect
        # back from Authentik - losing the OIDC state and failing every login.
        preserveCookieFlags = true;
      };
    };

  workarounds.romm-build = {
    body = ''
      nixpkgs' own romm builds again (Hydra has it). Drop the `package` override in
      modules/aspects/my/romm.nix (Node 24 for its frontend, skipped OpenTelemetry instrumentation
      tests), and this entry.
    '';

    obsoleteIfCached = inputs.nixpkgs.legacyPackages.x86_64-linux.romm;
  };
}

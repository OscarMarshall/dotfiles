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
      nkitDir = "${dataDir}/nkit";

      units = [
        "romm"
        "romm-igir"
        "romm-scan-worker"
        "romm-scheduler"
        "romm-streaming-worker"
        "romm-watcher"
        "romm-worker"
      ];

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
        inherit units;

        # RomM's Postgres DB (database.createLocally, default "romm") lives outside the dataset, so
        # `postgres` restores it with these files, from the same instant (backup.nix). `library/`
        # and `cache/` are
        # excluded: ROMs are bulky and re-obtainable, and `cache/` is just regenerated download
        # archives - everything irreplaceable (saves, states, the DB) still goes offsite.
        # `igir/` too: its inbox is ROMs on their way into `library/`, its DATs are downloads.
        backup = {
          exclude = [
            "${dataDir}/cache"
            "${dataDir}/library"
            nkitDir
            igirDir
          ];

          # Its trigger too, or it starts igir again mid-restore.
          restoreUnits = units ++ [ "romm-igir.path" ];
        };

        group = "romm";
        groupWritable = true;
        name = "romm";
        pool = "metalminds";
        postgres = "romm";
        samba = true;
        user = "romm";
      };

      nixos = { config, pkgs, ... }: {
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
          paths.romm-igir = {
            pathConfig.PathChanged = [
              "${igirDir}/dats"
              "${igirDir}/inbox"
              "${nkitDir}/fix/gamecube"
              "${nkitDir}/fix/wii"
            ];

            wantedBy = [ "paths.target" ];
          };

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
              mkdir -p -m 2770 ${igirDir}/{dats,inbox} ${nkitDir}/fix/{gamecube,wii}
            '';

            # RomM's Igir recipe (docs.romm.app, Tools/Igir-Collection-Manager): drop ROMs into
            # `igir/inbox/` and No-Intro/Redump DATs (the .dat files or their zips) into `igir/dats/`,
            # both over the Samba share. Every ROM whose checksum matches a retail DAT entry is
            # renamed, extracted and moved into `library/roms/<RomM platform>/` (a BIOS file into
            # `library/bios/<RomM platform>/`), where RomM's watcher picks it up; the rest stay in the
            # inbox. A CSV of what matched and what's missing lands in `igir/reports/`.
            #
            # Runs at boot (for whatever was left in the inbox), when something lands in the inbox, its
            # DATs or NKit's recovery files (`romm-igir.path`), or on `sudo systemctl start romm-igir`. The path unit fires
            # as soon as a file is created, while it's still being copied in, and isn't watching while
            # a run is going. So each pass first waits for the inbox to settle, and a run goes round
            # again while files landed during its last pass.
            romm-igir =
              let
                # NKit (github.com/Nanook/NKit): restores the GameCube/Wii images igir can't verify -
                # NKit-shrunk, WBFS, RVZ... - to the full disc they were made from, putting back the
                # update partition and channels they dropped from its recovery files. A native (.NET
                # AOT) binary linking only libc/libm, which loads ICU and OpenSSL at runtime.
                nkit = pkgs.stdenv.mkDerivation {
                  # An AOT binary carries data a strip would cut off.
                  dontStrip = true;

                  installPhase = ''
                    install -Dm755 nkit $out/libexec/nkit/nkit
                    mkdir -p $out/share/nkit
                    cp -r defaults nkit.yaml $out/share/nkit/
                    makeWrapper $out/libexec/nkit/nkit $out/bin/nkit \
                      --prefix LD_LIBRARY_PATH : ${
                        lib.makeLibraryPath [
                          pkgs.icu
                          pkgs.openssl
                        ]
                      }
                  '';

                  nativeBuildInputs = [
                    pkgs.autoPatchelfHook
                    pkgs.makeWrapper
                    pkgs.unzip
                  ];

                  pname = "nkit";
                  sourceRoot = ".";

                  src = pkgs.fetchurl {
                    hash = "sha256-6fYqAG5tuL28Lz58AG/6svp0VrOYClqqehKBriNLc+o=";
                    url = "https://github.com/Nanook/NKit/releases/download/v3.2.5/NKit_linux-x64_CLI_3.2.5.zip";
                  };

                  version = "3.2.5";
                  meta.mainProgram = "nkit";
                };

                # NKit's own default config with every path it reads or writes moved out of
                # `$appPath$` (the read-only store) and `$configPath$` (`$HOME/.config/nkit`, whatever
                # `--config` says) into `nkit/`, and igir's DATs for Redump verification. `scan-in` is
                # a folder nothing writes to, so a run never "verifies" against an earlier run's scan of
                # the same name instead of a DAT.
                nkitConfig = pkgs.runCommand "nkit.yaml" { nativeBuildInputs = [ pkgs.yq-go ]; } ''
                  yq '
                    .dat-match = "y" |
                    .log = "${nkitDir}/logs/$date$_log.txt" |
                    .results-out = "${nkitDir}/logs/results/$system$_$task$_results.txt" |
                    .scan-in = "${nkitDir}/scans-in" |
                    .scan-out = "${nkitDir}/scans/$system$/$task$" |
                    .temp = "${nkitDir}/tmp" |
                    .sys.gamecube.dat = "${igirDir}/dats//Nintendo - GameCube - *.dat" |
                    .sys.gamecube.fix-files = "${nkitDir}/fix/gamecube" |
                    .sys.gamecube.fix-info = "${nkit}/share/nkit/defaults/fix/fix_gamecube.yaml" |
                    .sys.wii.dat = "${igirDir}/dats//Nintendo - Wii - *.dat" |
                    .sys.wii.fix-files = "${nkitDir}/fix/wii" |
                    .sys.wii.fix-info = "${nkit}/share/nkit/defaults/fix/fix_wii.yaml"
                  ' ${nkit}/share/nkit/nkit.yaml > $out
                '';
              in
              {
                description = "Sort verified ROMs from the Igir inbox into RomM's library";
                wantedBy = [ "multi-user.target" ];

                path = [
                  pkgs.igir
                  nkit
                ];

                script = ''
                  # igir deletes the inbox itself once a move empties it (`--move-delete-dirs auto`), so
                  # put it back however the run ends, as romm's preStart makes it.
                  shared_dirs() { mkdir -p -m 2770 ${igirDir}/{dats,inbox} ${nkitDir}/fix/{gamecube,wii}; }
                  shared_dirs
                  trap shared_dirs EXIT
                  mkdir -p ${igirDir}/{reports,tmp}

                  if [ -z "$(find ${igirDir}/dats -type f -print -quit)" ]; then
                    # Not a failure: every boot would report one until DATs are added.
                    echo "No DAT files in ${igirDir}/dats - add No-Intro/Redump DATs there first."
                    exit 0
                  fi

                  igir_sort() {
                    igir move extract test report \
                      --dat ${igirDir}/dats/ \
                      --input ${igirDir}/inbox/ \
                      --input-checksum-quick false \
                      --input-checksum-min CRC32 \
                      --input-checksum-max SHA256 \
                      --temp-dir ${igirDir}/tmp \
                      --cache-path "$CACHE_DIRECTORY/igir.cache" \
                      "$@"
                    # Straight back, not just at exit: files keep landing while a run goes on.
                    shared_dirs
                  }

                  # Whether anything is left to sort: igir fails outright on an empty input directory.
                  inbox_empty() { [ -z "$(find ${igirDir}/inbox -type f -print -quit)" ]; }

                  # First, NKit: each image igir couldn't verify as it is gets restored to a full disc
                  # in `nkit/staging/`, and only one that then matches its Redump DAT entry moves into
                  # the inbox for igir (its source deleted); anything else is thrown away. A failure is
                  # remembered against what the attempt had to work with - the image, DATs and recovery
                  # files - so the same image isn't spent minutes on every run, but is tried again
                  # once new DATs or recovery files arrive.
                  mkdir -p ${nkitDir}/{logs,scans-in,staging,tmp}
                  install -m 644 ${nkitConfig} ${nkitDir}/nkit.yaml
                  touch ${nkitDir}/failed

                  # What a run reads that can still be arriving over Samba: the path unit fires on each.
                  watched="${igirDir}/dats ${igirDir}/inbox ${nkitDir}/fix"

                  started=$(mktemp)
                  while true; do
                    touch "$started"

                    if inbox_empty; then
                      echo "Nothing in ${igirDir}/inbox to sort."
                      break
                    fi

                    # Wait out copies still in progress: until nothing in them has changed for a minute -
                    # a half-copied DAT or recovery file fails as surely as a half-copied ROM. By ctime,
                    # which every write bumps and no client can set - unlike the mtime a copy may carry
                    # over from the source.
                    while [ -n "$(find $watched -type f -cmin -1 -print -quit)" ]; do
                      echo "Waiting for copies into $watched to finish..."
                      sleep 30
                    done

                    # Recovery files and DATs can arrive mid-run too.
                    context=$(find ${igirDir}/dats ${nkitDir}/fix -type f -printf '%s %T@ %p\n' | sort | md5sum)

                    find ${igirDir}/inbox -type f \( \
                      -iname '*.ciso' -o -iname '*.gcz' -o -iname '*.nkit.iso' -o \
                      -iname '*.rvz' -o -iname '*.wbfs' -o -iname '*.wia' \
                    \) -print0 | while IFS= read -r -d "" image; do
                      attempt="''${context%% *} $(stat -c '%s %Y' "$image") $image"
                      grep -qxF -- "$attempt" ${nkitDir}/failed && continue

                      rm -rf ${nkitDir}/staging/*
                      # stdin from /dev/null: the loop's own stdin is find's list of images. Its output
                      # through a file, not `tee /dev/stderr`: a service's stderr is the journal's socket,
                      # which can't be opened again by path.
                      if
                        HOME=${nkitDir} nkit fix "$image" --config ${nkitDir}/nkit.yaml \
                          --output ${nkitDir}/staging/ </dev/null >${nkitDir}/logs/last-fix.txt
                        cat ${nkitDir}/logs/last-fix.txt
                        grep -q 'VerifySuccess' ${nkitDir}/logs/last-fix.txt
                      then
                        # --backup: never over a same-named file already waiting in the inbox.
                        mv --backup=numbered ${nkitDir}/staging/* ${igirDir}/inbox/
                        rm -- "$image"
                      else
                        printf '%s\n' "$attempt" >> ${nkitDir}/failed
                        rm -rf ${nkitDir}/staging/*
                      fi
                    done

                    # BIOS files first, into the folder RomM hands its in-browser emulators them from
                    # (`--only-retail` alone would let them through as games). No-Intro marks them
                    # `[BIOS]` inside its system DATs; Redump has separate BIOS DATs.
                    igir_sort \
                      --only-bios \
                      --output '${dataDir}/library/bios/{romm}/' \
                      --report-output '${igirDir}/reports/igir_bios_%YYYY-%MM-%DDT%HH:%mm:%ss.csv'

                    inbox_empty && break
                    igir_sort \
                      --no-bios \
                      --only-retail \
                      --output '${dataDir}/library/roms/{romm}/' \
                      --report-output '${igirDir}/reports/igir_%YYYY-%MM-%DDT%HH:%mm:%ss.csv'

                    # Again if anything landed during this pass: the path unit wasn't watching.
                    [ -n "$(find $watched -type f -cnewer "$started" -print -quit)" ] || break
                  done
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
                  # Not `oneshot`: that would hold up boot (and `nixos-rebuild switch`) until a run
                  # finished. `systemctl start romm-igir` returns at once too; follow it with
                  # `journalctl -fu romm-igir`.
                  Type = "exec";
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

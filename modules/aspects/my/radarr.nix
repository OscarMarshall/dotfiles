{ lib, ... }:
let
  port = 7878;
in
{
  my.radarr =
    {
      administrators,
      global ? false,
    }:
    { host, ... }: {
      # Owned by Radarr's own native NixOS service user/group (`radarr`, confirmed via
      # `config.services.radarr.user`/`.group`) - zfs.nix's generic `dataset`-attribute consumer chowns
      # it once created, and `units` orders the `radarr.service` unit after that (avoids it starting
      # before this exists/is mounted - see zfs.nix's own comment on why that's a real risk).
      dataset = [
        {
          autoSnapshot = false;
          group = "radarr";
          groupWritable = true;
          guestAccess = true;
          name = "movies";
          pool = "metalminds";
          samba = true;
          units = [ "radarr" ];
          user = "radarr";
        }
        # Radarr's own state (its SQLite databases and config.xml), so it gets ZFS snapshots and the
        # offsite backup. Ownership only: no `groupWritable`, so its API key stays private to radarr.
        # `MediaCover/` (posters and fanart it re-downloads) stays on the root disk.
        {
          cache = [ "MediaCover" ];
          group = "radarr";
          name = "radarr";
          pool = "metalminds";
          units = [ "radarr" ];
          user = "radarr";
        }
      ];

      nixos = { config, ... }: {
        services.radarr = {
          enable = true;
          dataDir = "/metalminds/radarr";
          environmentFiles = [ config.age.secrets."radarr.env".path ];

          # Radarr only reaches this vhost via nginx (its port isn't opened in the firewall), and
          # every such request already passed the Authentik forward-auth gate in front of it - so
          # Radarr's own login is pure redundancy. `auth.required = "DisabledForLocalAddresses"`
          # used to paper over that by treating loopback-proxied requests as local, but ASP.NET
          # Core's forwarded-headers middleware rewrites the remote address from nginx's
          # X-Forwarded-For header before that check runs, so "local" actually tracked the real
          # client's address - true from the LAN, false the moment access came from anywhere else,
          # which is why the login started reappearing. `auth.method = "External"` (unlisted in
          # Radarr's own UI, but a real, supported value) sidesteps the IP heuristic entirely:
          # Radarr treats every request as already authenticated, full stop, leaving Authentik as
          # the sole real gate - matching what this was always supposed to do. `required` is
          # pinned to "Enabled" alongside it (rather than left unset) so nothing falls back to
          # Radarr's own persisted config.xml value, which could still be the old
          # "DisabledForLocalAddresses" - it's moot once `method` already authenticates every
          # request, but keeps that heuristic from silently reappearing if it ever weren't.
          settings.auth = {
            method = "External";
            required = "Enabled";
          };
        };

        users.users = {
          radarr.extraGroups = [ "qbittorrent" ];
        }
        // (lib.genAttrs administrators (user: {
          extraGroups = [ "radarr" ];
        }));
      };

      secrets = { secrets, ... }: {
        radarr-api-key = {
          generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 16";

          settings = {
            homepage = "radarr";
            terraform = "variable";
          };
        };

        "radarr.env".generator = {
          dependencies = { inherit (secrets) radarr-api-key; };

          script =
            {
              lib,
              decrypt,
              deps,
              ...
            }:
            ''
              printf 'RADARR__AUTH__APIKEY="%s"\n' "$(${decrypt} ${lib.escapeShellArg deps.radarr-api-key.file})"
            '';
        };
      };

      # Root folder, managed via terranix (Nix -> Terraform config, see modules/terranix.nix) and
      # the devopsarr/radarr provider - same pattern as authentik.nix. `radarr-api-key` below is
      # flagged `settings.terraform = "variable";` (not `= true;`) rather than relying on the
      # provider's implicit RADARR_API_KEY env-var pickup, because the SAME key also has to appear
      # as a plain RESOURCE ATTRIBUTE value in prowlarr.nix's `prowlarr_application_radarr`
      # (Prowlarr needs Radarr's own API key as data to sync indexers to it, not just as Radarr's
      # provider auth) - a `variable` is the only mode one secret can be read in from two different
      # places in the generated config.
      #
      # The qBittorrent download client below is built from the `torrent-client` attribute
      # (torrent-client.nix) - qbittorrent.nix is the one place that knows its real connection
      # details; this aspect just picks the entry and formats it into the
      # `radarr_download_client_qbittorrent` shape (`movie_category` is Radarr's own field name for
      # this - Sonarr's/Readarr's equivalents call it something else, see their own `terranix`
      # fields).
      #
      # `radarr_media_management` leaves `copy_using_hardlinks` on (Radarr's own default) - `movies`
      # (this aspect's own dataset, above) and `torrents` (qbittorrent.nix's) are separate ZFS
      # datasets, i.e. separate filesystems even though both sit under the same `metalminds` pool,
      # and a hardlink can never cross a filesystem boundary. That's fine: Radarr's own import always
      # requests `HardLink | Copy` together when this is on, so a same-filesystem import still gets
      # the cheap hardlink, and a cross-filesystem one (like this) transparently falls back to a
      # plain copy on the OS's own EXDEV error - no fallback-flag config needed. What DOES need
      # fixing, for either path, is the DELETE of the original that follows once qBittorrent's own
      # seed limit marks a download "done" (`torrent-client`'s `qbittorrent.nix` owns the source) -
      # solved centrally in zfs.nix's `dataset` attribute (its own `user`/`group`/`aclUsers` field
      # comments have the full story: a plain recursive chmod was enough for Radarr/Sonarr's own
      # native processes, which are real members of qbittorrent.nix's `qbittorrent` group, but
      # Bookshelf's containerized Readarr needed a POSIX ACL instead, since its base image's own
      # entrypoint silently drops whatever supplementary group `--group-add` requested). Every field
      # below has been reconciled against this instance's own actual live settings (via `tofu plan`
      # after importing), then further aligned with sonarr.nix's/bookshelf.nix's identical resources
      # on a couple of fields that had drifted across the three apps for no real reason - see the
      # resource's own comment, right above it, for which fields and why.
      #
      # These resources already exist by hand in the running instance; applying without importing
      # first would create duplicates (same situation `authentik_outpost.embedded` was in - see
      # authentik.nix's comment on that resource). One-time, via `nix develop .#<host>-tf`
      # (AUTHENTIK_TOKEN-style env sourcing is automatic, see modules/terranix.nix's `prefixText`):
      #
      #   tofu import radarr_root_folder.movies <id>                     # GET /api/v3/rootfolder
      #   tofu import radarr_download_client_qbittorrent.qbittorrent <id> # GET /api/v3/downloadclient
      #   tofu import radarr_media_management.default ""                 # GET /api/v3/config/mediamanagement
      terranix =
        {
          lib,
          host,
          torrent-client,
          ...
        }:
        let
          qbittorrent = lib.findFirst (
            tc: tc.kind == "qbittorrent"
          ) (throw "radarr.nix: no qbittorrent torrent-client entry found") torrent-client;
        in
        {
          provider.radarr = {
            api_key = "\${var.RADARR_API_KEY}";
            url = "https://radarr.${host.name}.${host.domain}";
          };

          resource = {
            radarr_download_client_qbittorrent.qbittorrent = {
              inherit (qbittorrent) host;
              inherit (qbittorrent) port;
              enable = true;
              movie_category = "radarr";
              movie_imported_category = "radarr-imported";
              name = "qBittorrent";
              priority = 1;
            };

            # Reconciled against the actual live values (`tofu plan` after importing), then aligned
            # with sonarr.nix's/bookshelf.nix's own identical resources on `delete_empty_folders` - the
            # three apps had drifted (each configured by hand at a different time) and there was no
            # reason for Radarr specifically to differ, so this picks the majority (2-of-3) value
            # (`download_propers_and_repacks` follows Profilarr instead - see below); everything
            # else (including `copy_using_hardlinks`, left at Radarr's own default -
            # see this resource's own header comment for why that's fine here) already matched
            # Radarr's real settings.
            radarr_media_management.default = {
              auto_rename_folders = false;
              auto_unmonitor_previously_downloaded_movies = false;
              chmod_folder = "775";
              chown_group = "";
              copy_using_hardlinks = true;
              create_empty_movie_folders = true;
              delete_empty_folders = true;
              # Must match what Profilarr syncs (the Dictionarry database's Radarr media settings - its
              # custom formats score propers/repacks instead), or the two revert each other on every run.
              download_propers_and_repacks = "doNotPrefer";
              enable_media_info = true;
              extra_file_extensions = "srt,ass";
              file_date = "none";
              import_extra_files = true;
              minimum_free_space_when_importing = 100;
              paths_default_static = false;
              recycle_bin = "";
              recycle_bin_cleanup_days = 7;
              rescan_after_refresh = "always";
              # Required since provider 2.6.0; Radarr's own defaults (no custom import script).
              script_import_path = "";
              set_permissions_linux = true;
              skip_free_space_check_when_importing = false;
              use_script_import = false;
            };

            radarr_root_folder.movies.path = "/metalminds/movies";
          };

          terraform.required_providers.radarr.source = "devopsarr/radarr";
          variable.RADARR_API_KEY.sensitive = true;
        };

      virtual-host = {
        inherit global port;
        # Radarr serves its REST API under /api; nginx.nix lets that through the Authentik
        # forward-auth gate untouched since unpackerr calls it directly with an API key,
        # machine-to-machine, with no browser session to carry an Authentik cookie.
        bypassAuthPaths = [ "^/api" ];
        group = "Arr Stack";

        homepage = {
          description = "Movie organizer/manager";

          widget = {
            api-key = true;
            enableQueue = true;
            type = "radarr";
            # Hit Radarr directly rather than through nginx/Authentik, since Homepage's
            # server-side widget fetch has no browser session to pass the forward-auth gate.
            url = "http://127.0.0.1:${toString port}";
          };
        };

        host = host.name;
        icon = "radarr.svg";
        label = "Radarr";
        name = "radarr";
        protected = true;
        # Radarr's UI keeps a SignalR (WebSocket) connection open for live queue/activity updates -
        # without this, nginx's recommendedProxySettings clears the Connection header
        # (see nginx.nix's `proxyWebsockets` comment) and the upgrade is refused.
        websockets = true;
      };
    };
}

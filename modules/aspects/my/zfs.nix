# The `dataset` attribute: any aspect can contribute one to request a ZFS dataset - declared once,
# consumed both by samba.nix (for the ones flagged `samba = true;`) and, below, by every host that
# includes `my.zfs`, which ensures each contributed dataset actually EXISTS (`zfs create`, if
# missing) and - optionally - is owned by a specific user/group, before anything that mounts it as
# a container volume gets a chance to race it.
#
# Record shape:
#   name        - (required) dataset name, mounted at `<pool>/<name>` (ZFS's own mountpoint
#                 inheritance - nothing here overrides `mountpoint`, so this assumes the pool's own
#                 mountpoint is `/<pool>`, true for every pool in this repo so far).
#   pool        - (required) the ZFS pool this dataset belongs to.
#   backup      - (optional, attrset or `{ config, pkgs, ... }: {...}` function) settings for this
#                 dataset's offsite backup via my.backup (backup.nix), which reads a ZFS snapshot of
#                 it taken at the same instant as every other dataset's: restic job options (e.g.
#                 `exclude`), `backupPrepareCommand`/`backupCleanupCommand` (run just before and
#                 after that snapshot - to pause a service for it, or copy in state kept outside the
#                 dataset), and `restoreCommand`/`restoreUnits` for `restore <name>` - see
#                 backup.nix's `restoreScript`. A function (same deferred-value pattern as
#                 minecraft-servers.nix's `worlds.<name>.server`) when they need pkgs- or
#                 config-derived values. Every dataset with `autoSnapshot` (below) is backed up, so
#                 this only carries settings.
#   postgres    - (optional, str) a database in the shared Postgres cluster, owned by the role of
#                 the same name, that the service keeps outside this dataset: `restore <name>`
#                 puts it back from the cluster's own backup of the same instant as these files -
#                 see backup.nix's `restoreScript`.
#   properties  - (optional, attrset of str) ZFS properties (e.g. `recordsize = "16K";`), passed to
#                 `zfs create -o` so they apply to everything written into a new dataset (including
#                 `migrateFrom`'s copy), and re-applied with `zfs set` on every run, so a value
#                 changed by hand doesn't stick. Properties like `recordsize` only affect data written
#                 after they're set: adding one to an existing dataset leaves its current files as
#                 they are.
#   migrateFrom - (optional, str) an old state directory (e.g. `/var/lib/<service>`) whose contents
#                 are copied into the dataset once (`cp -a`, so owners and modes are kept), before
#                 any of `units` starts, and before `user`/`group` re-owns the copy. A
#                 `.migrated-from` file in the dataset marks it done, so it never runs again. It
#                 refuses (failing the unit, so `units` don't start) when the dataset already
#                 holds data that would be overwritten. The old directory is left in place: check
#                 the service runs from the dataset, then delete it by hand - and remove
#                 `migrateFrom` too. Left in, it would copy a stale directory into the dataset
#                 again if the marker ever went missing (a recreated dataset) while the old
#                 directory still exists.
#   autoSnapshot - (optional, bool, default true) have zfs-auto-snapshot (`services.zfs.autoSnapshot`,
#                 below) snapshot it, by setting `com.sun:auto-snapshot` on it - zfstools only
#                 snapshots datasets with that property `true`. It also decides the offsite backup
#                 (backup.nix): `false` turns off both. Set `false` only for large datasets of
#                 non-personal data that can be downloaded again (videos, music...); a dataset declared
#                 more than once is off if any declaration says so. A value set by hand is reset
#                 (`zfs inherit`; the pool sets none) at the next boot, or when any dataset's
#                 `autoSnapshot` changes (`zfs-auto-snapshot-properties`, below). Turning it off
#                 doesn't delete existing snapshots: zfstools stops pruning them, so destroy them by
#                 hand.
#   samba       - (optional, bool) share it via Samba - see samba.nix.
#   guestAccess - (optional, bool) allow guest (unauthenticated) Samba access - see samba.nix.
#   user/group  - (optional) recursively chown the dataset to this user:group on every activation
#                 (only the entries not already so, which keeps every other file's ctime - and so
#                 restic's "unchanged" - as it was). Set them for any dataset whose service runs as a
#                 non-root user and doesn't create its own folder: a `migrateFrom` copy keeps the old
#                 owner, but only once, so a recreated dataset would otherwise be root's. Both fields
#                 must be given together, or neither. Recursive (not just the dataset root) so a
#                 uid/gid repin self-heals existing content too - the tradeoff is a full tree walk on
#                 every activation, so avoid this for datasets expected to hold a very large number
#                 of files.
#   groupWritable - (optional, bool, default false; only with `user`/`group`) also recursively
#                 `chmod g+rwX` (again only the entries missing it), for a dataset other users reach
#                 as GROUP members and must write into: a Samba share you write to through the
#                 group, or the `torrents` downloads radarr/sonarr import from - discovered the hard
#                 way when Readarr's completed-download import (a same-fs rename where possible,
#                 else copy-then-delete-original across the `torrents`/`books` dataset boundary - see
#                 bookshelf.nix's/radarr.nix's/sonarr.nix's own `hardlinks_copy` comment) failed to
#                 delete the original: `torrents` had `qbittorrent:qbittorrent` ownership but 755
#                 permissions, which starves even qbittorrent's OWN group of write. Off by default:
#                 it would open an app's own state (databases, API keys) to everyone in its group,
#                 and Postgres refuses a group-writable data directory.
#   aclUsers    - (optional, list of str) recursively grant each listed username `rwX` via a POSIX
#                 ACL, in addition to (not instead of) `user`/`group`. For an identity that reaches
#                 this dataset as neither the owning user nor (effectively) the owning group - needed
#                 for a container whose entrypoint does its own PUID/PGID privilege-drop internally
#                 and discards whatever supplementary groups `--group-add` requested at the
#                 OCI-runtime level in the process: confirmed live via `/proc/<pid>/status` for
#                 bookshelf.nix's own Readarr process, which never actually carries qbittorrent's
#                 group despite `--group-add=${gid}` in its `extraOptions` (see qbittorrent.nix's own
#                 `torrents` dataset comment for the full story - `user`/`group`'s own `chmod g+rwX`
#                 was never going to help THIS identity, since it was never really a group member to
#                 begin with). Sets `acltype=posixacl` on the dataset (not retroactive to a dataset's
#                 already-existing entries if it was ever `off`, but every ACL operation below applies
#                 regardless, same call) and applies each user's grant as BOTH a real ACL entry
#                 (covers existing content) and a DEFAULT ACL entry in one `setfacl` invocation (so
#                 newly-created files/dirs inherit it too, regardless of the writing process's own
#                 umask - stronger, for this specific purpose, than `qbittorrent.nix`'s own `UMask`,
#                 though that stays too as a reasonable baseline independent of this).
#   bindTo      - (optional, str) bind-mount the dataset at this path inside each of `units`
#                 (systemd `BindPaths`), so a service keeps seeing its old directory while the files
#                 live on the dataset. Only for a service that stores absolute paths to its own data
#                 in its database or config (Plex), where pointing its data-directory option at the
#                 dataset would leave those paths dangling: prefer that option whenever the service
#                 supports moving, since outside `units` (a shell, other services) the old path is
#                 just an empty folder on the root disk. That includes systemd itself: a path it reads
#                 or deletes for the service (`PIDFile`) must use the dataset's real path. Usually
#                 paired with `migrateFrom` set to the same path.
#   cache       - (optional, list of str, default []) folders inside the dataset (relative paths)
#                 whose contents the service regenerates by itself (thumbnails, transcodes, cover
#                 art): kept on the root disk at `/var/cache/zfs-datasets/<pool>/<name>/<folder>`,
#                 out of snapshots and the offsite backup, and bind-mounted back into each of
#                 `units` (at `bindTo` when set). A `podman-*` unit gets no bind: the container
#                 mounts that path itself, as a volume. The dataset keeps the folder only as an
#                 empty mount point. The setup service moves whatever a folder holds (in the
#                 dataset, or in `migrateFrom` before it's copied) there first; when both hold data
#                 (a restore from before the folder became a cache), it deletes the dataset's copy.
#   units       - (optional, list of str) `systemd.services.<name>` keys (bare names, no `.service`
#                 suffix - e.g. `"podman-profilarr"`, one of nix-minecraft's own
#                 `"minecraft-server-<world>"` names) that read/write this dataset and must not
#                 start before it's guaranteed to exist (and be owned, if `user`/`group` are set) -
#                 every listed unit gets `after`/`requires` on this dataset's own ensure-service
#                 injected automatically. This is the ONLY thing that actually needs a real
#                 dependency: a plain `dataset` declaration on its own guarantees nothing gets
#                 created or ordered by itself.
#
# Typed with `attributeRecord` (modules/attribute-record.nix): the defaults below are the ones every
# reader already assumed, and the remaining fields stay absent when unset, since samba.nix,
# backup.nix and this file test for them with `?`.
{ lib, attributeRecord, ... }: {
  den.attributes.dataset = {
    description = "ZFS datasets required by aspects, optionally shared via Samba and/or owned by a specific user";

    type = attributeRecord {
      options = {
        aclUsers = lib.mkOption {
          default = [ ];
          type = lib.types.listOf lib.types.str;
        };

        autoSnapshot = lib.mkOption {
          default = true;
          type = lib.types.bool;
        };

        cache = lib.mkOption {
          default = [ ];
          type = lib.types.listOf lib.types.str;
        };

        groupWritable = lib.mkOption {
          default = false;
          type = lib.types.bool;
        };

        guestAccess = lib.mkOption {
          default = false;
          type = lib.types.bool;
        };

        name = lib.mkOption { type = lib.types.str; };
        pool = lib.mkOption { type = lib.types.str; };

        samba = lib.mkOption {
          default = false;
          type = lib.types.bool;
        };

        units = lib.mkOption {
          default = [ ];
          type = lib.types.listOf lib.types.str;
        };
      };

      name = "dataset";

      optional = [
        "backup"
        "bindTo"
        "group"
        "migrateFrom"
        "postgres"
        "properties"
        "user"
      ];
    };
  };

  my.zfs = pools: {
    nixos =
      {
        config,
        pkgs,
        dataset,
        ...
      }:
      let
        # One `{ unit; datasetService; }` pair per (dataset, consuming unit) - flattened first,
        # then grouped BACK by unit below, since a single unit could plausibly need to wait on more
        # than one dataset (not true of anything currently in this repo, but `lib.recursiveUpdate`-
        # style merging across dataset entries would silently DROP one dataset's `after`/`requires`
        # if two entries both named the same unit and were merged one at a time - grouping first
        # avoids that trap entirely).
        cacheRoot = d: "/var/cache/zfs-datasets/${d.pool}/${d.name}";
        # One oneshot service per dataset, named `zfs-dataset-<pool>-<name>` - `units` (see the
        # record-shape comment above) is how a consumer gets ordered against it; nothing does so
        # automatically otherwise.
        #
        # This can't be a plain `systemd.tmpfiles.rule`: `systemd-tmpfiles-setup.service` runs
        # `Before = [ "sysinit.target" ]`, but these pools are `boot.zfs.extraPools` (not the root
        # filesystem), imported/mounted by `zfs-import.target`/`zfs-mount.service`, both reached via
        # `zfs.target`'s own `wantedBy = [ "multi-user.target" ]` - long after sysinit.target. A
        # tmpfiles rule would run first, creating (and chowning) a plain directory on the root
        # filesystem that the real mount then silently shadows once it happens - permissions on the
        # actual dataset never change. Ordering this after `zfs-import.target` instead (needed
        # either way, to create a dataset that doesn't exist yet - there's no mount for
        # `RequiresMountsFor` to wait on until AFTER we've created it) sidesteps that entirely.
        # It also runs after `zfs-mount.service`: the pools are imported with `zpool import -N`
        # (no mounting), so otherwise at boot it could chown (and run tmpfiles in) the empty
        # directory under a not-yet-mounted dataset. Only `after`, not `requires`: zfs-mount
        # restarts whenever it changes (a ZFS update), and `requires` would pass that restart on to
        # every dataset's consumers. zfs.target already starts it at boot.
        ensureDatasetService = d: {
          name = "zfs-dataset-${d.pool}-${d.name}";

          value = {
            after = [
              "zfs-import.target"
              "zfs-mount.service"
            ];

            description = "Ensure ZFS dataset ${d.pool}/${d.name} exists";
            requires = [ "zfs-import.target" ];

            serviceConfig = {
              ExecStart = pkgs.writeShellScript "ensure-zfs-dataset-${d.pool}-${d.name}" (
                ''
                  set -eu
                  ${zfs}/bin/zfs list -H ${lib.escapeShellArg "${d.pool}/${d.name}"} >/dev/null 2>&1 \
                    || ${zfs}/bin/zfs create -p ${propertyArgs "-o " d} ${lib.escapeShellArg "${d.pool}/${d.name}"}
                ''
                + lib.optionalString ((d.properties or { }) != { }) ''
                  ${zfs}/bin/zfs set ${propertyArgs "" d} ${lib.escapeShellArg "${d.pool}/${d.name}"}
                ''
                # Before the migration, so `migrateFrom`'s caches never reach the dataset (Plex's 64 GB of
                # previews: a rename, as both are on the root disk) and its "dataset already holds data"
                # check doesn't see the mount points made below.
                + lib.optionalString (d.cache != [ ]) (
                  ''
                    # Moves folder $1 to $2 (absent or empty): a rename on the same filesystem, else a
                    # copy under a temporary name, renamed when complete, before the original goes.
                    move_cache() {
                      [ -d "$1" ] && [ -n "$(${pkgs.coreutils}/bin/ls -A "$1")" ] || return 0
                      ${pkgs.coreutils}/bin/rmdir "$2" 2>/dev/null || true
                      if [ -e "$2" ]; then
                        # Both hold data, e.g. after restoring a point from before the folder became a
                        # cache. Keep the copy the app has been using: it regenerates the rest.
                        echo "Deleting $1: $2 already holds this cache." >&2
                        ${pkgs.coreutils}/bin/rm -rf "$1"
                        return 0
                      fi
                      ${pkgs.coreutils}/bin/mkdir -p "$(${pkgs.coreutils}/bin/dirname "$2")"
                      if [ "$(${pkgs.coreutils}/bin/stat -c %d "$1")" = "$(${pkgs.coreutils}/bin/stat -c %d "$(${pkgs.coreutils}/bin/dirname "$2")")" ]; then
                        ${pkgs.coreutils}/bin/mv "$1" "$2"
                      else
                        ${pkgs.coreutils}/bin/rm -rf "$2.partial"
                        ${pkgs.coreutils}/bin/cp -a "$1" "$2.partial"
                        ${pkgs.coreutils}/bin/mv "$2.partial" "$2"
                        ${pkgs.coreutils}/bin/rm -rf "$1"
                      fi
                    }
                  ''
                  + lib.concatMapStrings (
                    c:
                    let
                      dst = lib.escapeShellArg "${cacheRoot d}/${c}";
                    in
                    lib.optionalString (d ? migrateFrom) ''
                      [ -e ${lib.escapeShellArg "/${d.pool}/${d.name}/.migrated-from"} ] \
                        || move_cache ${lib.escapeShellArg "${d.migrateFrom}/${c}"} ${dst}
                    ''
                    + ''
                      move_cache ${lib.escapeShellArg "/${d.pool}/${d.name}/${c}"} ${dst}
                    ''
                  ) d.cache
                )
                + lib.optionalString (d ? migrateFrom) ''
                  mnt=${lib.escapeShellArg "/${d.pool}/${d.name}"}
                  from=${lib.escapeShellArg d.migrateFrom}
                  if [ ! -e "$mnt/.migrated-from" ]; then
                    if [ -d "$from" ] && [ -n "$(${pkgs.coreutils}/bin/ls -A "$from")" ]; then
                      if [ -n "$(${pkgs.coreutils}/bin/ls -A "$mnt")" ]; then
                        echo "Refusing to copy $from into $mnt: it already holds data. Merge them by hand, then create $mnt/.migrated-from." >&2
                        exit 1
                      fi
                      ${pkgs.coreutils}/bin/cp -a "$from/." "$mnt/"
                    fi
                    echo "$from" > "$mnt/.migrated-from"
                  fi
                ''
                # The empty mount point in the dataset, and the folder bound onto it.
                + lib.concatMapStrings (
                  c:
                  let
                    dst = lib.escapeShellArg "${cacheRoot d}/${c}";
                  in
                  ''
                    ${pkgs.coreutils}/bin/mkdir -p ${lib.escapeShellArg "/${d.pool}/${d.name}/${c}"}
                    if [ ! -d ${dst} ]; then
                      ${pkgs.coreutils}/bin/mkdir -p ${dst}
                  ''
                  + lib.optionalString (d ? user) ''
                    ${pkgs.coreutils}/bin/chown ${lib.escapeShellArg "${d.user}:${d.group}"} ${dst}
                  ''
                  + ''
                    fi
                  ''
                ) d.cache
                # Other modules' tmpfiles rules can point inside a dataset (paperless's
                # `media`/`consume`, immich's media location, ...). They hit the same shadowing as
                # above, so the folders they made would be hidden by the mount: Paperless then
                # refused to start. Re-apply them on the mounted dataset (a no-op for a dataset with
                # no rules inside it).
                + ''
                  ${config.systemd.package}/bin/systemd-tmpfiles --create --prefix=${lib.escapeShellArg "/${d.pool}/${d.name}"}
                ''
                # Only the entries that need it: `chown`/`chmod` bump a file's ctime even when nothing
                # changes, and restic re-reads every file whose ctime moved - a no-op `chown -R` of
                # `pictures` turned its next backup into a 2.5-hour read of all 378 GB. Symlinks are
                # left alone, as `chown -R`/`chmod -R` left them (`-h`: never the file one points to).
                # The `chmod` test is `g+rwX` spelled out: group rw, and x for a directory or for a
                # file with any x bit.
                + lib.optionalString (d ? user) ''
                  ${pkgs.findutils}/bin/find ${lib.escapeShellArg "/${d.pool}/${d.name}"} \
                    \( ! -user ${lib.escapeShellArg d.user} -o ! -group ${lib.escapeShellArg d.group} \) \
                    -exec ${pkgs.coreutils}/bin/chown -h ${lib.escapeShellArg "${d.user}:${d.group}"} {} +
                ''
                + lib.optionalString (d ? user && d.groupWritable) ''
                  ${pkgs.findutils}/bin/find ${lib.escapeShellArg "/${d.pool}/${d.name}"} ! -type l \
                    \( \( -type d ! -perm -g=rwx \) -o \( ! -type d ! -perm -g=rw \) -o \( ! -type d -perm /a=x ! -perm -g=x \) \) \
                    -exec ${pkgs.coreutils}/bin/chmod g+rwX {} +
                ''
                + lib.optionalString ((d.aclUsers or [ ]) != [ ]) (
                  ''
                    ${zfs}/bin/zfs set acltype=posixacl ${lib.escapeShellArg "${d.pool}/${d.name}"}
                  ''
                  + lib.concatMapStrings (aclUser: ''
                    ${pkgs.acl}/bin/setfacl -R -m ${lib.escapeShellArg "u:${aclUser}:rwX,d:u:${aclUser}:rwX"} ${lib.escapeShellArg "/${d.pool}/${d.name}"}
                  '') d.aclUsers
                )
              );

              RemainAfterExit = true;
              Type = "oneshot";
            };
          };
        };
        propertyArgs =
          prefix: d:
          lib.concatMapStringsSep " " (p: prefix + lib.escapeShellArg "${p.name}=${p.value}") (
            lib.attrsToList (d.properties or { })
          );
        unitDatasetPairs = lib.concatMap (
          d:
          map (unit: {
            inherit unit;

            # Quoted: paths can hold spaces (Plex's "Plex Media Server"), which systemd splits on.
            bindPath =
              lib.optional (d ? bindTo) "/${d.pool}/${d.name}:${d.bindTo}"
              ++ lib.optionals (!lib.hasPrefix "podman-" unit) (
                map (c: ''"${cacheRoot d}/${c}:${d.bindTo or "/${d.pool}/${d.name}"}/${c}"'') d.cache
              );

            datasetService = "zfs-dataset-${d.pool}-${d.name}.service";
          }) (d.units or [ ])
        ) dataset;
        unitOrderingServices = lib.mapAttrs (
          _unit: pairs:
          let
            bindPaths = lib.concatMap (p: p.bindPath) pairs;
          in
          {
            after = map (p: p.datasetService) pairs;
            requires = map (p: p.datasetService) pairs;
          }
          // lib.optionalAttrs (bindPaths != [ ]) { serviceConfig.BindPaths = bindPaths; }
        ) (lib.groupBy (p: p.unit) unitDatasetPairs);
        # The userland matching whichever kernel module is actually loaded (e.g. cachyos-kernel.nix's
        # `zfs_cachyos`), not nixpkgs' default `pkgs.zfs`.
        zfs = config.boot.zfs.package;
      in
      {
        # No kernel choice here: the host's kernel aspect owns that (harmony's my.cachyos-kernel
        # ships its own ZFS module), and NixOS fails the build if the chosen kernel can't build ZFS.
        boot = {
          supportedFilesystems = [ "zfs" ];

          zfs = {
            extraPools = pools;
            forceImportRoot = false;
          };
        };

        services.zfs = {
          autoScrub.enable = true;
          autoSnapshot.enable = true;
          trim.enable = true;
        };

        # Disjoint name spaces (`zfs-dataset-*` vs. whatever each consumer's own unit is named), so
        # a plain `//` can't drop anything here.
        systemd.services =
          lib.listToAttrs (map ensureDatasetService dataset)
          // unitOrderingServices
          // lib.optionalAttrs (dataset != [ ]) {
            # `autoSnapshot`, applied in one unit of its own rather than in each dataset's
            # `zfs-dataset-*` service: consumers `requires` those, so changing their scripts would
            # make a switch stop and restart every service on the dataset. Nothing depends on this
            # one. Like any oneshot, it runs at boot and again when its script changes.
            zfs-auto-snapshot-properties = {
              description = "Set which ZFS datasets zfs-auto-snapshot snapshots";
              wantedBy = [ "multi-user.target" ];
              after = lib.unique (map (d: "zfs-dataset-${d.pool}-${d.name}.service") dataset);

              serviceConfig = {
                ExecStart = pkgs.writeShellScript "zfs-auto-snapshot-properties" (
                  ''
                    set -eu
                  ''
                  # One line per dataset, off if any of its declarations says so: `books` is declared
                  # by both Bookshelf instances and storyteller.nix, and must not depend on their order.
                  + lib.concatStrings (
                    lib.mapAttrsToList (name: ds: ''
                      ${zfs}/bin/zfs ${
                        if lib.all (d: d.autoSnapshot or true) ds then "set com.sun:auto-snapshot=true" else "inherit com.sun:auto-snapshot"
                      } ${lib.escapeShellArg name}
                    '') (lib.groupBy (d: "${d.pool}/${d.name}") dataset)
                  )
                );

                RemainAfterExit = true;
                Type = "oneshot";
              };
            };
          };
      };
  };
}

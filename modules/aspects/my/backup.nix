let
  # The account-level B2 key ID (paired with the b2-application-key secret below) that
  # authenticates the `b2` Terraform provider - shared across every host that includes this
  # aspect, since there's only one Backblaze account, not one per host. Unlike `applicationKeyId`
  # (still a my.backup parameter below - it genuinely varies per host, one bucket-scoped key
  # each), duplicating THIS at every host's own call site would just be the same literal typed N
  # times, and a key rotation would mean hunting down N call sites instead of one - so it lives
  # here once instead.
  #
  # A plain Nix value, not a secret, despite sitting right next to ones that are - Backblaze
  # documents applicationKeyId as visible/findable in the console at any time (like a username),
  # unlike applicationKey itself (shown once, at creation, like a password). Same "identifier,
  # not a credential" distinction dns.nix draws for `host.cloudflare-zone-id`.
  accountApplicationKeyId = "004119677af80560000000004";
in
{
  # `bucket` is the single source of truth for both restic's repository (below) and the
  # Terraform-managed b2_bucket resource (in `terranix`, below) - so there's exactly one place to
  # rename it, rather than a Nix-side string and a Terraform-side string drifting apart.
  #
  # `applicationKeyId` is a plain Nix value, not a secret, despite sitting right next to ones
  # that are - same reasoning as `accountApplicationKeyId` above, but this one genuinely does
  # vary per host (each host's own bucket-scoped key), so it stays a parameter. `null` by default
  # for the same reason: the bucket (via `terranix`, below) has to exist before this key can even
  # be created (see the bootstrap TODO in harmony.nix), but there's no reason to wait on that
  # before wiring this aspect in. While it's null, `nixos` below defines no restic jobs at all,
  # rather than jobs that are guaranteed to fail authentication the moment a rebuild actually
  # applies them.
  #
  # `jobs` adds restic jobs for plain paths, for hosts (or data) without ZFS datasets - an attrset
  # of job name -> restic job options (`paths` at minimum), or a `{ config, pkgs, ... }: {...}`
  # function returning them (same deferred-value pattern as a dataset's `backup`). They share the
  # daily timer, maintenance job, bucket and credentials with the dataset jobs.
  #
  # The bucket's `terranix` resource below only takes effect on a host that also includes
  # `my.terranix`.
  my.backup =
    {
      bucket,
      applicationKeyId ? null,
      jobs ? { },
    }:
    { host, ... }:
    let
      # The bucket-scoped restic key is genuinely different per host (each host gets its own
      # bucket - see the per-host-bucket discussion this aspect was built from), so its secret
      # name - and therefore its `rekeyFile` - has to be too. Without `-${host.name}`, a second
      # host including this aspect would rekey the exact same `secrets/backup-b2-*.age` file
      # harmony uses, silently handing it a key that has no access to ITS bucket.
      #
      # `b2-application-key` (below, no per-host suffix) deliberately does NOT get this treatment
      # - it authenticates Terraform against the ONE Backblaze account every host shares, so
      # reusing the same key/secret across hosts is correct, not a bug.
      backupKeySecretName = "backup-b2-application-key-${host.name}";
      # Generated secrets all land in one flat `secrets/generated/` directory, keyed only by
      # secret name, so these need the host suffix too - otherwise a second host would silently
      # reuse harmony's generated B2 env (harmony's key ID) and restic password.
      envSecretName = "backup-b2-env-${host.name}";
      passwordSecretName = "backup-restic-password-${host.name}";
    in
    {
      nixos =
        {
          config,
          lib,
          pkgs,
          dataset,
          ...
        }:
        let
          # Every backup job (datasets + `jobs`), as name -> restic options, before the shared
          # settings below are layered on.
          allJobs =
            assert lib.assertMsg (
              lib.intersectLists (lib.attrNames datasetJobs) (lib.attrNames jobs) == [ ]
            ) "my.backup: a `jobs` entry has the same name as a backed-up dataset";
            datasetJobs // lib.mapAttrs (_: j: if lib.isFunction j then j { inherit config pkgs; } else j) jobs;
          # `backup-<job>` (root, on the host): runs that job now - the same
          # `restic-backups-<job>.service` the nightly timer starts - following its log, and failing
          # if the backup does. A dataset job first takes its own snapshot (`snapshotScript`), a
          # Postgres-backed one together with the cluster's (and backs that up too), so its restore
          # has a database from the same instant; both snapshots are deleted afterwards. Ctrl-C
          # only stops watching; the backup carries on, and a snapshot still in use is left for
          # `restore-snapshots-prune`.
          backupScript =
            name:
            let
              d = lib.findFirst (t: t.name == name) null targets;
              snapJobs = lib.optionals (d != null) ([ name ] ++ lib.optional (d ? postgres) cluster.name);
              units = map (job: "restic-backups-${job}.service") (if d != null then snapJobs else [ name ]);
            in
            pkgs.writeShellApplication {
              name = "backup-${name}";

              runtimeInputs = [
                config.systemd.package
                snapshotScript
              ];

              text = ''
                # A running job would just be joined, and given this run's snapshot to release.
                for unit in restic-zfs-snapshot.service ${lib.escapeShellArgs units}; do
                  if systemctl is-active -q "$unit"; then
                    echo "backup-${name}: $unit is running, try again once it's done" >&2
                    exit 1
                  fi
                done
                ${lib.optionalString (d != null) "restic-zfs-snapshot take ${lib.escapeShellArgs snapJobs}"}
                journalctl --follow --lines 0 ${lib.concatMapStringsSep " " (unit: "--unit ${unit}") units} &
                trap 'kill $!${lib.optionalString (d != null) "; restic-zfs-snapshot release ${lib.escapeShellArgs snapJobs}"}' EXIT
                systemctl start ${lib.escapeShellArgs units}
                echo "Backed up. Its snapshots: restic-${name} snapshots ${
                  lib.escapeShellArgs (
                    lib.concatMap (path: [
                      "--path"
                      path
                    ]) allJobs.${name}.paths
                  )
                }"
              '';
            };
          # The shared Postgres cluster's own dataset (postgresql.nix), when it's backed up here:
          # a dataset with `postgres` backs up its files and restores its database from the
          # cluster's backup of the same instant.
          cluster =
            let
              found = lib.findFirst (d: "/${d.pool}/${d.name}" == dirOf config.services.postgresql.dataDir) null targets;
            in
            assert lib.assertMsg (
              found != null || !lib.any (d: d ? postgres) targets
            ) "my.backup: a dataset sets `postgres`, but the Postgres cluster's own directory isn't a backed-up dataset";
            found;
          datasetJobs = lib.listToAttrs (
            map (
              d:
              let
                opts = optsFor d;
              in
              lib.nameValuePair d.name (
                {
                  paths = [ "/${d.pool}/${d.name}" ];
                }
                // removeAttrs opts [
                  "backupCleanupCommand"
                  "backupPrepareCommand"
                  "restoreCommand"
                  "restoreUnits"
                ]
                // {
                  # Pairs a Postgres-backed dataset's backup with the cluster's from the same
                  # snapshot (`restoreScript`). systemd fills the variable in from the job's
                  # EnvironmentFile (below).
                  extraBackupArgs = opts.extraBackupArgs or [ ] ++ [
                    "--tag"
                    "\${RESTIC_ZFS_SNAPSHOT}"
                  ];
                }
              )
            ) targets
          );
          datasetServices = map (d: "restic-backups-${d.name}.service") targets;
          # `pg-extract-db <copy of the cluster's dataset> <database>`: prints a dump of one
          # database from a copy of the whole cluster (a restored backup, or a clone of a ZFS
          # snapshot), by starting a throwaway Postgres on it - no network port, its own socket
          # directory - which recovers from its write-ahead log as after a power cut, then
          # stopping it. The copy is changed by that recovery, so it has to be a scratch one.
          #
          # Its own config file: the copy's `postgresql.conf` is a link into the Nix store that
          # may be gone. Only the settings it needs from the live one: the login rules, and the
          # preloaded libraries (Immich's `vchord`) the databases' extensions need.
          # `postmaster.pid` is deleted first: the live server wrote it, and its PID is still
          # running, so Postgres would refuse to start.
          extractScript =
            let
              conf = pkgs.writeText "pg-extract-db.conf" (
                lib.concatStrings (
                  lib.mapAttrsToList (
                    name: value:
                    "${name} = '${
                      lib.replaceStrings [ "'" ] [ "''" ] (if lib.isList value then lib.concatStringsSep "," value else toString value)
                    }'\n"
                  ) (lib.getAttrs (lib.intersectLists (lib.attrNames settings) keep) settings)
                )
              );
              keep = [
                "hba_file"
                "ident_file"
                "shared_preload_libraries"
              ];
              major = baseNameOf config.services.postgresql.dataDir;
              settings = config.services.postgresql.settings;
            in
            pkgs.writeShellApplication {
              name = "pg-extract-db";

              runtimeInputs = [
                config.services.postgresql.finalPackage
                pkgs.coreutils
                pkgs.util-linux
              ];

              text = ''
                data=$1/${major}
                if [ "$(cat "$data/PG_VERSION" 2>/dev/null)" != ${major} ]; then
                  echo "pg-extract-db: $data isn't a Postgres ${major} cluster" >&2
                  exit 1
                fi
                rm -f "$data/postmaster.pid"
                sock=$(mktemp -d)
                chown postgres "$sock"
                stop() {
                  runuser -u postgres -- pg_ctl -D "$data" stop -m immediate >/dev/null 2>&1 || true
                  rm -rf "$sock"
                }
                trap stop EXIT
                if ! runuser -u postgres -- pg_ctl -D "$data" -l "$sock/log" -w -t 3600 \
                  -o "-c config_file=${conf} -c listen_addresses=''' -c unix_socket_directories=$sock" start >/dev/null; then
                  cat "$sock/log" >&2
                  exit 1
                fi
                runuser -u postgres -- pg_dump -h "$sock" -d "$2"
              '';
            };
          hookArray =
            name: lib.concatMapStrings (d: " [${d.name}]=${hookScript d name}") (lib.filter (d: (optsFor d) ? ${name}) targets);
          # A hook script (`backupPrepareCommand` and friends) of dataset `d`, stopping at its first
          # failure.
          hookScript = d: name: pkgs.writeShellScript "${d.name}-${name}" ("set -e\n" + (optsFor d).${name});
          jobServices = map (name: "restic-backups-${name}.service") (lib.attrNames allJobs);
          # `backup` is either an attrset or a `{ config, pkgs, ... }: {...}` function returning restic
          # job option overrides - the same deferred-value pattern
          # minecraft-servers.nix uses for `worlds.<name>.server`, needed here because `dataset`
          # is plain data assembled before `pkgs` exists at an owning aspect's own call site.
          #
          # Its `backupPrepareCommand` and `backupCleanupCommand` don't go to restic: they run
          # just before and after the dataset's snapshot is taken (`snapshotScript`), not around
          # the upload - to pause a service for that instant, or copy in state kept outside the
          # dataset.
          optsFor =
            d:
            assert lib.assertMsg
              (
                !(d ? postgres)
                || lib.any (u: u.name == d.postgres && (u.ensureDBOwnership or false)) config.services.postgresql.ensureUsers
              )
              "my.backup: dataset ${d.name}'s database ${d.postgres} must be owned by a role of the same name (services.postgresql.ensureUsers with ensureDBOwnership)";
            if lib.isFunction (d.backup or null) then
              d.backup { inherit config pkgs; }
            else if lib.isAttrs (d.backup or null) then
              d.backup
            else
              { };
          # `restore-<dataset>` (root, on the host): puts a dataset back the way a restic snapshot
          # has it. `restore-<dataset> [snapshot-id]` restores that snapshot (default: the
          # latest one OF THIS DATASET - every dataset shares one repository, hence `--path`).
          # `restore-<dataset> --undo` rolls back to the ZFS snapshot the latest restore took first,
          # then deletes it, so a second `--undo` takes back the restore before that one.
          # `restore-snapshots-prune` (below) deletes those snapshots after `undoDays`.
          #
          # It checks the snapshot exists and no backup of this repository is running, then pauses
          # the nightly backups. Before restoring, it runs the dataset's `backupPrepareCommand`
          # (best effort - the thing being restored may be what's broken), snapshots the dataset
          # and runs `backupCleanupCommand`, as a backup does. Then it stops `restoreUnits`
          # (default: the dataset's `units`), restores the files in place, runs `restoreCommand`
          # (puts back state kept outside the dataset - the inverse of `backupPrepareCommand`),
          # runs `backupCleanupCommand` again, and starts again whatever the stop took down that
          # was running: the units, and what depends on them (stopping Postgres stops every
          # service using it).
          #
          # A dataset with `postgres` also gets its database back from the same instant: the
          # cluster's backup with the same `restic-<time>` tag (`snapshotScript`), restored into a
          # scratch dataset, or for `--undo` a clone of the cluster snapshot taken with the undo
          # snapshot. `pg-extract-db` dumps the one database from it while the service still runs;
          # once the service is stopped, the database is dropped, recreated (so tables from later
          # migrations don't survive) and loaded.
          #
          # `restoreUnits` and `units` answer different questions: `units` waits for the dataset at
          # boot, `restoreUnits` is whatever uses the data being replaced - for a database, the
          # services using that database, wherever its files are. So a dataset that only holds a
          # backup copy of state kept elsewhere (headscale.nix's SQLite copy), or nothing but a
          # `postgres` (authentik.nix), has no `units` but does need `restoreUnits`.
          #
          # Restores deleting files the snapshot doesn't have (restic's `--delete`, within the
          # dataset only) - a Postgres cluster restored over newer files would be corrupt - unless
          # the dataset has an `exclude`: an excluded path, like romm.nix's ROM `library/`, is
          # missing from every snapshot and would go too.
          restoreScript =
            d:
            let
              dataset = "${d.pool}/${d.name}";
              hook = name: lib.optionalString (opts ? ${name}) "${hookScript d name}\n";
              opts = optsFor d;
              path = "/${dataset}";
              pg = d ? postgres;
              run = "${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin";
              # A bare name is a service; a suffixed one (nextcloud.nix's `nextcloud-cron.timer`) is kept.
              units = map (unit: if lib.hasInfix "." unit then unit else "${unit}.service") (opts.restoreUnits or d.units or [ ]);
            in
            pkgs.writeShellApplication {
              name = "restore-${d.name}";

              runtimeInputs = [
                config.boot.zfs.package
                config.systemd.package
                pkgs.coreutils
                pkgs.gawk
                pkgs.gnugrep
                pkgs.jq
              ]
              ++ lib.optional pg extractScript;

              text = ''
                if [ "$(id -u)" != 0 ]; then
                  echo "restore-${d.name}: run as root" >&2
                  exit 1
                fi
                usage() {
                  echo "usage: restore-${d.name} [restic-snapshot-id | --undo]" >&2
                  exit 1
                }
                [ $# -le 1 ] || usage
                case ''${1:-latest} in
                  --undo) undo=true ;;
                  -*) usage ;;
                  *)
                    undo=false
                    snapshot=''${1:-latest}
                    ;;
                esac
                umask 077
                stamp=$(date -u +%Y%m%dT%H%M%SZ)

                # Everything that can fail on a typo or a busy repository fails here, before
                # anything is stopped or changed.
                if $undo; then
                  target=$(zfs list -H -o name -s creation -t snapshot -d 1 ${dataset} | grep '@pre-restore-[0-9]' | tail -n 1 || true)
                  if [ -z "$target" ]; then
                    echo "restore-${d.name}: no restore to undo (none in the last ${toString undoDays} days)" >&2
                    exit 1
                  fi
                  ${lib.optionalString pg ''
                    clusterTarget=${cluster.pool}/${cluster.name}@pre-restore-${d.name}-''${target##*@pre-restore-}
                    if ! zfs list -H "$clusterTarget" >/dev/null 2>&1; then
                      echo "restore-${d.name}: $clusterTarget, its database from then, is missing" >&2
                      exit 1
                    fi
                  ''}
                  prompt="Roll ${path}${lib.optionalString pg " and database ${d.postgres}"} back to $target, from before its latest restore, deleting every snapshot of ${path} taken since?"
                  retry="restore-${d.name} --undo"
                else
                  # `latest` pinned to an ID now: a nightly backup after a failed restore would make
                  # `latest` the half-restored state, so a retry has to name this one.
                  found=$(restic-${d.name} snapshots --json --path ${path} "$snapshot" |
                    jq -r '.[0] | "\(.short_id) \(.time[0:16] | sub("T"; "_")) \((.tags // []) | map(select(startswith("restic-"))) | first // "-")"')
                  read -r snapshot time ${if pg then "tag" else "_"} <<< "$found"
                  ${lib.optionalString pg ''
                    clusterSnapshot=""
                    if [ "$tag" != - ]; then
                      clusterSnapshot=$(restic-${cluster.name} snapshots --json --path /${cluster.pool}/${cluster.name} --tag "$tag" |
                        jq -r '.[0].short_id // empty')
                    fi
                    if [ -z "$clusterSnapshot" ]; then
                      echo "restore-${d.name}: snapshot $snapshot has no backup of the Postgres cluster from the same run, so no matching database" >&2
                      exit 1
                    fi
                  ''}
                  prompt="Overwrite ${path}${lib.optionalString pg " and database ${d.postgres}"} with restic snapshot $snapshot (''${time/_/ })?"
                  retry="restore-${d.name} $snapshot"
                fi
                for job in restic-zfs-snapshot.service restic-backups-${d.name}.service ${lib.optionalString pg "restic-backups-${cluster.name}.service"} restic-backups-maintenance.service; do
                  if systemctl is-active -q "$job"; then
                    echo "restore-${d.name}: $job is running, try again once it's done" >&2
                    exit 1
                  fi
                done
                read -rp "$prompt [y/N] " answer
                [ "$answer" = y ] || exit 1

                # A nightly backup mid-restore would upload the half-restored dataset as its newest
                # snapshot. `Persistent` catches up on start.
                ${lib.optionalString pg ''
                  scratch=${cluster.pool}/restore-scratch-${d.name}-$stamp
                ''}
                finish() {
                  status=$?
                  ${lib.optionalString pg ''
                    if zfs list -H "$scratch" >/dev/null 2>&1; then zfs destroy -r "$scratch"; fi
                  ''}
                  systemctl start restic-backups-daily.timer
                  if [ "$status" != 0 ]; then echo "restore-${d.name} failed. To try again: $retry" >&2; fi
                }
                systemctl stop restic-backups-daily.timer
                trap finish EXIT

                ${lib.optionalString pg ''
                  # The database, dumped while the service still runs.
                  if $undo; then
                    zfs clone "$clusterTarget" "$scratch"
                  else
                    zfs create "$scratch"
                    restic-${cluster.name} restore "$clusterSnapshot:/${cluster.pool}/${cluster.name}" --target "/$scratch"
                  fi
                  pg-extract-db "/$scratch" ${d.postgres} > "/$scratch/db.sql"
                ''}
                if ! $undo; then
                  ${lib.optionalString (opts ? backupPrepareCommand) ''
                    ${hookScript d "backupPrepareCommand"} \
                      || echo "restore-${d.name}: couldn't capture the current state, continuing - --undo won't bring back anything kept outside ${path}" >&2
                  ''}
                  zfs snapshot ${dataset}@pre-restore-"$stamp"${lib.optionalString pg " ${cluster.pool}/${cluster.name}@pre-restore-${d.name}-\"$stamp\""}
                  echo "Took an undo snapshot. To undo this restore, even a failed one, until $(date -d '+${toString undoDays} days' +%F): restore-${d.name} --undo"
                  # The snapshot holds those copies now. Left in place, any the restic snapshot
                  # lacks would survive the restore and be put back as if they came from it.
                  ${hook "backupCleanupCommand"}
                fi

                stop=(${lib.escapeShellArgs units})
                running=()
                if [ ''${#stop[@]} -gt 0 ]; then
                  # The units and what depends on them, whichever of those are running now.
                  mapfile -t affected < <(
                    printf '%s\n' "''${stop[@]}"
                    systemctl list-dependencies --reverse --plain "''${stop[@]}" | awk 'NF { print $1 }'
                  )
                  for unit in "''${affected[@]}"; do
                    if systemctl is-active -q "$unit"; then running+=("$unit"); fi
                  done
                  systemctl stop "''${stop[@]}"
                fi

                if $undo; then
                  zfs rollback -r "$target"
                else
                  restic-${d.name} restore "$snapshot:${path}" --target ${path}${lib.optionalString (!(opts ? exclude)) " --delete"}
                fi
                ${hook "restoreCommand"}${hook "backupCleanupCommand"}${lib.optionalString pg ''
                  ${run}/dropdb --if-exists --force ${d.postgres}
                  ${run}/createdb -O ${d.postgres} ${d.postgres}
                  # shellcheck disable=SC2024 # root reads the dump (0600), postgres doesn't need to
                  ${run}/psql --quiet --output=/dev/null --single-transaction -v ON_ERROR_STOP=1 -d ${d.postgres} < "/$scratch/db.sql"
                  zfs destroy -r "$scratch"
                ''}
                # Only once its state is back in place: a failed undo keeps it, to try again.
                if $undo; then
                  zfs destroy "$target"
                  ${lib.optionalString pg ''zfs destroy "$clusterTarget"''}
                fi
                start=()
                for unit in "''${running[@]}"; do
                  if ! systemctl is-active -q "$unit"; then start+=("$unit"); fi
                done
                if [ ''${#start[@]} -gt 0 ]; then systemctl start "''${start[@]}"; fi

                if $undo; then echo "Undone."; else echo "Restored."; fi
              '';
            };
          runDir = "/run/restic-zfs-snapshot";
          # `restic-zfs-snapshot take|release <dataset job>...` (root): `take` snapshots those
          # datasets as `@restic-<unix time>` - one `zfs snapshot` per pool, so all of a pool's
          # at the same instant - and points each job at its snapshot; `release` deletes them.
          #
          # Restic reads a snapshot, not the live dataset: files copied while a service writes them
          # (a database mid-transaction, a file mid-save) can't be restored torn, and a
          # Postgres-backed dataset's files match the cluster's (`restoreScript`). Each job's
          # service sees its snapshot mounted read-only at the dataset's own path (its
          # `BindReadOnlyPaths`, below, through the `/run/restic-zfs-snapshot/<job>` link), so
          # restic records the real paths, compares with the previous night's backup, and
          # restores to the right place; the snapshot's name goes to restic as a tag
          # (`<job>.env`).
          #
          # A dataset's `backupPrepareCommand` runs just before the snapshot and its
          # `backupCleanupCommand` just after, even if the snapshot fails. A dataset whose prepare
          # step fails isn't snapshotted, so its backup fails (with no link to mount) instead of
          # uploading a snapshot of whatever state it was left in.
          snapshotScript = pkgs.writeShellApplication {
            name = "restic-zfs-snapshot";

            runtimeInputs = [
              config.boot.zfs.package
              pkgs.coreutils
            ];

            text = ''
              declare -A dataset=(${lib.concatMapStrings (d: " [${d.name}]=${lib.escapeShellArg "${d.pool}/${d.name}"}") targets} )
              declare -A prepare=(${hookArray "backupPrepareCommand"} )
              declare -A cleanup=(${hookArray "backupCleanupCommand"} )
              [ $# -ge 2 ] || {
                echo "usage: restic-zfs-snapshot take|release <dataset job>..." >&2
                exit 1
              }
              mode=$1
              shift
              for job in "$@"; do
                if [ -z "''${dataset[$job]:-}" ]; then
                  echo "restic-zfs-snapshot: $job isn't a backed-up dataset" >&2
                  exit 1
                fi
              done
              mkdir -p ${runDir}
              case $mode in
                take)
                  name=restic-$(date +%s)
                  declare -A snapshots=()
                  prepared=()
                  taken=()
                  clean() {
                    for job in "''${prepared[@]}"; do
                      if [ -n "''${cleanup[$job]:-}" ]; then
                        "''${cleanup[$job]}" || echo "restic-zfs-snapshot: $job's cleanup failed" >&2
                      fi
                    done
                    prepared=()
                  }
                  trap clean EXIT
                  for job in "$@"; do
                    rm -f "${runDir}/$job" "${runDir}/$job.env"
                    prepared+=("$job")
                    if [ -n "''${prepare[$job]:-}" ] && ! "''${prepare[$job]}"; then
                      echo "restic-zfs-snapshot: preparing $job failed, so it isn't snapshotted and its backup fails" >&2
                      continue
                    fi
                    pool=''${dataset[$job]%%/*}
                    snapshots[$pool]+=" ''${dataset[$job]}@$name"
                    taken+=("$job")
                  done
                  for pool in "''${!snapshots[@]}"; do
                    # shellcheck disable=SC2086 # one word per snapshot
                    zfs snapshot ''${snapshots[$pool]}
                  done
                  clean
                  for job in "''${taken[@]}"; do
                    ln -sfn "/''${dataset[$job]}/.zfs/snapshot/$name" "${runDir}/$job"
                    echo "RESTIC_ZFS_SNAPSHOT=$name" > "${runDir}/$job.env"
                  done
                  ;;
                release)
                  for job in "$@"; do
                    if [ -e "${runDir}/$job.env" ]; then
                      name=$(cut -d= -f2 "${runDir}/$job.env")
                      zfs destroy "''${dataset[$job]}@$name" || echo "restic-zfs-snapshot: couldn't delete ''${dataset[$job]}@$name" >&2
                    fi
                    rm -f "${runDir}/$job" "${runDir}/$job.env"
                  done
                  ;;
                *)
                  echo "restic-zfs-snapshot: unknown mode $mode" >&2
                  exit 1
                  ;;
              esac
            '';
          };
          # Every dataset is backed up offsite except the ones opted out of ZFS auto-snapshots
          # (zfs.nix's `autoSnapshot = false`, for large downloadable non-personal data) - one rule
          # decides both, so the two lists can't drift apart. One entry per dataset: a dataset
          # declared more than once (`books`) takes its backup settings from the one declaration
          # that has any.
          targets =
            let
              hasSettings = d: lib.any (k: d ? ${k}) settings;
              pick =
                ds:
                let
                  withSettings = lib.filter hasSettings ds;
                in
                assert lib.assertMsg (
                  lib.length withSettings <= 1
                ) "my.backup: dataset ${(lib.head ds).name} has backup settings in more than one declaration";
                if withSettings == [ ] then lib.head ds else lib.head withSettings;
              settings = [
                "backup"
                "postgres"
              ];
            in
            assert lib.assertMsg (lib.all (d: !(lib.isBool (d.backup or { }))) dataset)
              "my.backup: `backup = true/false` is gone - every dataset with auto-snapshots is backed up (see zfs.nix's `autoSnapshot`); `backup` only carries settings now";
            assert lib.assertMsg (lib.all (
              d: !(d ? sqlite)
            ) dataset) "my.backup: `sqlite` is gone - backups read a ZFS snapshot, which SQLite recovers from like a power cut";
            # A dataset's snapshot doesn't hold the datasets inside it, so their files would be
            # missing from its backup - and `restore --delete` would empty them.
            assert lib.assertMsg (lib.all (
              d: !(lib.any (o: o.pool == d.pool && lib.hasPrefix "${d.name}/" o.name) dataset)
            ) dataset) "my.backup: a dataset has another dataset inside it, which its backup (of a ZFS snapshot) wouldn't include";
            lib.concatMap (
              ds:
              if lib.all (d: d.autoSnapshot or true) ds then
                [ (pick ds) ]
              else
                assert lib.assertMsg (
                  !lib.any hasSettings ds
                ) "my.backup: dataset ${(lib.head ds).name} has backup settings but `autoSnapshot = false`, so it isn't backed up";
                [ ]
            ) (lib.attrValues (lib.groupBy (d: "${d.pool}/${d.name}") dataset));
          # How long `restore-<dataset> --undo` works: the undo snapshots are pruned after this
          # many days - the same window `pruneOpts` keeps every restic snapshot for, below.
          undoDays = 31;
        in
        # No restic jobs at all until `applicationKeyId` is real - see this file's header
        # comment. The bucket itself (`terranix`, below) is unaffected; it's a separate class,
        # not gated on this.
        lib.optionalAttrs (applicationKeyId != null) {
          environment.systemPackages =
            map restoreScript targets ++ map backupScript (lib.attrNames allJobs) ++ [ snapshotScript ];

          services.restic.backups =
            lib.mapAttrs (
              _: opts:
              {
                environmentFile = config.age.secrets.${envSecretName}.path;
                initialize = true;
                passwordFile = config.age.secrets.${passwordSecretName}.path;
                repository = "b2:${bucket}:/";
              }
              // opts
              // {
                # Overridden AFTER a job's own options, not before - these three keys are what
                # actually implement the "one shared timer, one shared maintenance job" design
                # (`restic-backups-daily`/`maintenance`, below), so a per-dataset `backup = { pkgs,
                # ... }: {...}` override (`optsFor`, above) or a `jobs` entry - meant for things
                # like `backupPrepareCommand`/`backupCleanupCommand` - must not be able to silently
                # reintroduce its own timer or its own `forget --prune`/`check`.
                pruneOpts = [ ];
                runCheck = false;
                timerConfig = null;
              }
            ) allJobs
            // {
              # `forget --prune` and `check` (restic's own module runs both, in this order, after
              # `backup` - see its header comment on `pruneOpts`) act on the WHOLE repository, not
              # on whichever dataset's own service happens to invoke them - `forget` without a
              # `--path`/`--tag` filter here considers every dataset's snapshots, and `check`
              # always walks the entire pack/index set regardless of what was just backed up. So
              # giving every dataset's own service its own `pruneOpts`/`runCheck` (the original
              # design) didn't make those operations "per dataset" - it just ran the same
              # whole-repository maintenance four times a night instead of once, and since those
              # both need an EXCLUSIVE repository lock (unlike plain `backup`, which only needs a
              # shared one - multiple datasets backing up to the same repo concurrently is fine),
              # those four redundant runs would race each other for it: confirmed in production
              # as nightly, rotating "repository is already locked" failures across whichever
              # datasets lost the race. One shared job, ordered after every dataset backup (see
              # `systemd.services.restic-backups-maintenance.after`, below), does the same
              # cleanup/verification work without the redundant B2 reads or the lock contention.
              #
              # `forget` groups snapshots by host and paths (its default), not by tag, so the
              # `restic-<time>` tag every dataset backup carries doesn't stop it from pruning.
              maintenance = {
                environmentFile = config.age.secrets.${envSecretName}.path;
                passwordFile = config.age.secrets.${passwordSecretName}.path;

                pruneOpts = [
                  # Must cover at least the 30-day Object Lock retention below (31d for a day of
                  # margin against scheduling jitter/clock skew) - otherwise `forget --prune`
                  # would try to delete pack/snapshot objects B2 is still refusing to delete
                  # (anything younger than 7 days that isn't a weekly/monthly keeper falls in
                  # that gap under keep-daily/weekly/monthly alone), and prune would fail. Every
                  # `--keep-*` rule is OR'd together, so this only ADDS retention on top of the
                  # ones below, never removes it.
                  "--keep-within 31d"
                  "--keep-daily 7"
                  "--keep-weekly 4"
                  "--keep-monthly 6"
                ];

                repository = "b2:${bucket}:/";
                runCheck = true;
                timerConfig = null;
              };
            };

          systemd = {
            # restic's own module doesn't order its generated services against anything - each
            # backed-up dataset's own zfs-dataset-<pool>-<name>.service (zfs.nix) must exist before
            # that dataset's own restic-backups-<name>.service runs, and (see `restic-backups-daily`
            # below) `maintenance` needs every dataset's own backup to have finished first, since it
            # takes an EXCLUSIVE repository lock (`check`/`forget --prune`) that would conflict with
            # a dataset backup still using the shared one. No ordering is needed BETWEEN the
            # dataset backups themselves - only `maintenance` needs the exclusive lock, so they're
            # free to run concurrently against each other.
            #
            # Plain `after` (no `requires`) so one dataset's backup failing doesn't stop
            # `maintenance` from still running (or block sibling datasets from being requested) -
            # cleanup/verification should still happen for whatever DID succeed. The same for
            # `restic-zfs-snapshot`: a job that `requires`d it would retake every dataset's
            # snapshot whenever it's started on its own (`backup-<job>` takes its own instead).
            services =
              lib.listToAttrs (
                map (
                  d:
                  lib.nameValuePair "restic-backups-${d.name}" {
                    after = [
                      "restic-zfs-snapshot.service"
                      "zfs-dataset-${d.pool}-${d.name}.service"
                    ];

                    requires = [ "zfs-dataset-${d.pool}-${d.name}.service" ];

                    # Both fail the job when `restic-zfs-snapshot` didn't snapshot its dataset.
                    serviceConfig = {
                      BindReadOnlyPaths = [ "${runDir}/${d.name}:/${d.pool}/${d.name}" ];

                      EnvironmentFile = lib.mkForce [
                        config.age.secrets.${envSecretName}.path
                        "${runDir}/${d.name}.env"
                      ];
                    };
                  }
                ) targets
              )
              // {
                # A single shared timer (`restic-backups-daily.timer` -> this service, not any
                # individual restic-backups-*.service - see `timerConfig = null` above) rather than
                # one timer per restic job. This matters for the SAME reason the ordering above only
                # works: two units' `after`/`before` ordering is only honored by systemd if a job
                # for BOTH ends up in the same transaction - it's a NO-OP otherwise ("If a unit is
                # not going to be started, no ordering dependency is created" - systemd.unit(5)).
                # Two units each fired by their OWN independent daily timer aren't guaranteed to
                # land in one transaction even if they happen to elapse at the same instant, so
                # `restic-backups-maintenance.service` racing the dataset backups for the exclusive
                # lock (this aspect's original bug) could still happen with per-job timers. Starting
                # this one unit pulls every restic job in through its `wants` (not `requires`, so
                # one dataset failing to even START doesn't stop its siblings), all in one
                # transaction, which is what makes the `after`/`requires` ordering above reliable.
                #
                # A oneshot SERVICE that does nothing itself, not a `.target` (what this used to
                # be): a target, once started, stays `active` forever (it has no process to exit),
                # and systemd never fires a timer again while the unit it triggered is still active
                # (`next_elapse` stays null) - so the old target-based design only ever ran one
                # backup per boot (confirmed live: harmony went 2026-11-11..22 without a reboot and
                # without a single backup). This service exits immediately and goes back to
                # `inactive`, so the timer re-arms every night. It also means
                # switch-to-configuration-ng never restarts it on a switch (it restarts every
                # ACTIVE `.target` unconditionally, which is why the old target needed
                # `X-OnlyManualStart`; an inactive service with no `wantedBy` is never started by a
                # switch).
                restic-backups-daily = {
                  description = "Start every restic backup job, then maintenance, in one transaction";

                  serviceConfig = {
                    ExecStart = "${pkgs.coreutils}/bin/true";
                    Type = "oneshot";
                  };

                  wants =
                    jobServices
                    ++ [ "restic-backups-maintenance.service" ]
                    ++ lib.optionals (targets != [ ]) [
                      "restic-zfs-snapshot.service"
                      "restic-zfs-snapshot-release.service"
                    ];
                };

                restic-backups-maintenance.after = jobServices;
              }
              // lib.optionalAttrs (targets != [ ]) {
                # Tonight's snapshots of every backed-up dataset, at one instant (`snapshotScript`).
                restic-zfs-snapshot = {
                  description = "Snapshot every backed-up dataset for tonight's backups";
                  before = datasetServices;

                  serviceConfig = {
                    ExecStart = "${lib.getExe snapshotScript} take ${lib.escapeShellArgs (map (d: d.name) targets)}";
                    Type = "oneshot";
                  };
                };

                # Once every job is done with them. Outside the jobs' own `ExecStopPost`: a
                # snapshot still mounted in a job's namespace couldn't be deleted.
                restic-zfs-snapshot-release = {
                  description = "Delete tonight's backup snapshots";
                  after = datasetServices;

                  serviceConfig = {
                    ExecStart = "${lib.getExe snapshotScript} release ${lib.escapeShellArgs (map (d: d.name) targets)}";
                    Type = "oneshot";
                  };
                };
              }
              // {
                # The undo snapshots `restore-<dataset>` takes (above) aren't named like
                # zfs-auto-snapshot's own, so nothing else ever deletes them, and one pins every
                # block the dataset had then. Nor `restic-zfs-snapshot`'s, left behind only when a
                # backup was interrupted (a power cut, Ctrl-C in `backup-<job>`): a day is plenty.
                restore-snapshots-prune = {
                  description = "Delete restore-<dataset> undo snapshots older than ${toString undoDays} days, and stale backup snapshots";
                  path = [ config.boot.zfs.package ];

                  script = ''
                    now=$(date +%s)
                    for dataset in ${lib.escapeShellArgs (map (d: "${d.pool}/${d.name}") targets)}; do
                      zfs list -H -p -o name,creation -t snapshot -d 1 "$dataset" |
                        while read -r name created; do
                          if { [[ $name == *@pre-restore-* ]] && [ "$created" -lt $(( now - ${toString undoDays} * 24 * 60 * 60 )) ]; } ||
                            { [[ $name == *@restic-* ]] && [ "$created" -lt $(( now - 24 * 60 * 60 )) ]; }; then
                            zfs destroy "$name"
                          fi
                        done
                    done
                  '';

                  serviceConfig.Type = "oneshot";
                  startAt = "daily";
                };
              };

            timers.restic-backups-daily = {
              # Activates the same-named `restic-backups-daily.service` above (systemd.timer(5)'s
              # default `Unit=`).
              timerConfig = {
                OnCalendar = "daily";
                Persistent = true;
              };

              wantedBy = [ "timers.target" ];
            };
          };
        };

      secrets =
        { lib, secrets, ... }:
        {
          ${passwordSecretName}.generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -base64 32";

          # An account-level B2 key (no bucket restriction, so it can create buckets - NOT the
          # narrow, bucket-scoped one below), used ONLY to authenticate the `b2` Terraform
          # provider below. Every host that runs Terraform decrypts it, laptops included, so it
          # can't delete anything: a stolen copy must not be able to wipe any host's backups. The
          # web console can't pick capabilities, so create it with `backblaze-b2`
          # (nixpkgs#backblaze-b2; plain `b2` is Boost's build tool), authorized with the master key:
          #
          #   backblaze-b2 key create terraform-no-delete listBuckets,readBuckets,writeBuckets,readBucketRetentions,writeBucketRetentions,readBucketEncryption,writeBucketEncryption,readBucketReplications,readBucketNotifications,readBucketLogging
          #
          # Never add deleteFiles, deleteBuckets, deleteKeys, bypassGovernance (lifts the Object
          # Lock below) or writeKeys (lets it mint a key with any capability). Pair it with the
          # plain `accountApplicationKeyId` above, not a second secret, then `agenix
          # rekey -a`. Terraform reads it as B2_APPLICATION_KEY (modules/terranix.nix derives that
          # env var straight from this secret's own name).
          #
          # Deliberately shared across every host that includes this aspect (no `-${host.name}`
          # suffix) - see this file's header comment for why that's correct here, unlike
          # `backupKeySecretName` below.
          b2-application-key = {
            rekeyFile = ../../../secrets/b2-application-key.age;
            settings.terraform = true;
          };
        }
        # Declared ONLY once `applicationKeyId` is real, not just gated at the point of use
        # (`nixos` above already does that) - `escapeShellArg applicationKeyId` would silently
        # coerce `null` into an EMPTY quoted string rather than erroring (confirmed: `nix eval
        # --expr 'lib.escapeShellArg null'` -> `"''"`), so if this were declared unconditionally, a
        # stray `agenix generate -a` run while `applicationKeyId` is still null would happily
        # generate a `backup-b2-env-<host>` with a blank B2_ACCOUNT_ID and freeze it there - agenix
        # generate never revisits a secret that already has a value. Not declaring it at all until
        # there's a real value to bake in means there's nothing to prematurely (and silently)
        # generate wrong.
        //
          # The bucket-scoped key is gated the same way: it can only be created once the bucket
          # exists, which (on a host that runs its own Terraform) is after the first rekey + switch -
          # declaring it earlier makes `agenix rekey` fail on the missing file.
          lib.optionalAttrs (applicationKeyId != null) {
            # The B2 application key restic itself uses - an external credential from Backblaze,
            # not something this repo can generate. Author it by hand via `agenix edit
            # secrets/${backupKeySecretName}.age` (Backblaze -> App Keys -> Add a New Application
            # Key, scoped to just THIS host's backup bucket - paired with the plain
            # `applicationKeyId` parameter above, not a second secret), then `agenix rekey -a`.
            # `intermediary` because nothing reads this directly - only the generator below, which
            # folds it into restic's expected B2_ACCOUNT_KEY env var (B2_ACCOUNT_ID comes straight
            # from the plain `applicationKeyId` parameter instead, no decrypt needed for that half).
            #
            # Deliberately NOT the same credential as b2-application-key above - this one is scoped
            # to just this host's backup bucket (least privilege for the thing that runs
            # unattended, daily); that one is a broader, account-level key that only Terraform ever
            # touches.
            ${backupKeySecretName} = {
              intermediary = true;
              rekeyFile = ../../../secrets + "/${backupKeySecretName}.age";
            };

            ${envSecretName}.generator = {
              dependencies.${backupKeySecretName} = secrets.${backupKeySecretName};

              script =
                {
                  lib,
                  decrypt,
                  deps,
                  ...
                }:
                # Decrypted into a variable and checked first: a failed decrypt inside printf's own `$(...)` (e.g. a YubiKey touch that
                # timed out) yields "", and agenix generate never revisits the empty key it saved.
                ''
                  key="$(${decrypt} ${lib.escapeShellArg deps.${backupKeySecretName}.file})" || exit 1
                  if [ -z "$key" ]; then
                    echo ${lib.escapeShellArg "decrypting ${backupKeySecretName} gave an empty value"} >&2
                    exit 1
                  fi
                  printf 'B2_ACCOUNT_ID=%s\n' ${lib.escapeShellArg applicationKeyId}
                  printf 'B2_ACCOUNT_KEY=%s\n' "$key"
                '';
            };
          };

      # `nix run .#harmony-tf.plan` / `.#harmony-tf` - see dns.nix's own header comment for the
      # full command list; same terranix mechanism, just a different provider.
      terranix = {
        # `application_key_id` is set directly (not a secret - see the plain-value comment up
        # top); `application_key` isn't set here at all - the provider reads it from
        # B2_APPLICATION_KEY (the b2-application-key secret above), so nothing sensitive lands in
        # this config or in Terraform state via the provider block itself.
        provider.b2.application_key_id = accountApplicationKeyId;

        resource.b2_bucket.backup = {
          bucket_name = bucket;
          # Nothing in this bucket is meant to be fetched by URL - only ever by restic, which
          # reads it back out using the same application key it writes with.
          bucket_type = "allPrivate";

          # Object Lock: even a fully compromised restic application key (this host's own
          # backup-b2-application-key-<host.name> secret, above) can't delete or overwrite an
          # object during its retention window, and neither can the account-level key above (no
          # bypassGovernance). Governance mode (not compliance) so a key created by hand from the
          # master key with bypassGovernance could still shorten/remove it in a real emergency,
          # rather than being locked out permanently by a misconfiguration.
          file_lock_configuration = [
            {
              default_retention = [
                {
                  mode = "governance";

                  period = [
                    {
                      duration = 30;
                      unit = "days";
                    }
                  ];
                }
              ];

              is_file_lock_enabled = true;
            }
          ];
        };

        terraform.required_providers.b2.source = "Backblaze/b2";
      };
    };
}

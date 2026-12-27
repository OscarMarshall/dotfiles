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
          # `backup <job>` (root, on the host, through `commands` below): runs that job now,
          # following its log, and fails if the backup does. A dataset job takes its own snapshot (`snapshotScript`), a
          # Postgres-backed one together with the cluster's (and backs that up too), so its restore
          # has a database from the same instant. It shares nothing with any other run - its own
          # snapshots, links and process, not the nightly job's unit - so it runs alongside the
          # nightly backup or another `backup <job>`, refusing only while one of its datasets is
          # being restored (`lockText`). The run is a transient unit, so Ctrl-C only stops
          # watching: the backup carries on, keeping its snapshots like the nightly run's. A `jobs`
          # entry (no dataset) just starts its own service.
          backupScript =
            name:
            let
              d = lib.findFirst (t: t.name == name) null targets;
              run = pkgs.writeShellApplication {
                name = "backup-${name}-run";

                runtimeInputs = [
                  pkgs.coreutils
                  pkgs.util-linux
                  snapshotScript
                ];

                text = ''
                  dir=${runDir}/$1
                  ${lockText {
                    jobs = snapJobs;
                    mode = "-s";
                    wait = false;
                    what = "backup ${name}";
                  }}
                  trap 'restic-zfs-snapshot release "$dir"' EXIT
                  restic-zfs-snapshot take "$dir" ${lib.escapeShellArgs snapJobs}
                  failed=0
                  pids=()
                  ${lib.concatMapStrings (job: ''
                    if [ -e "$dir/${job}.env" ]; then
                      # A `.zfs/snapshot/<name>` directory is mounted on first access, and can't be
                      # bind-mounted before: open it here, so the new namespace starts with it.
                      ls "$dir/${job}/" > /dev/null
                      unshare --mount --propagation private ${lib.getExe (upload job)} "$dir" &
                      pids+=("$!")
                    else
                      failed=1
                    fi
                  '') snapJobs}
                  for pid in "''${pids[@]}"; do wait "$pid" || failed=1; done
                  exit "$failed"
                '';
              };
              snapJobs = lib.optionals (d != null) ([ name ] ++ lib.optional (d ? postgres) cluster.name);
              # One job's upload, in a private mount namespace (`unshare`) where its snapshot is
              # bind-mounted at the dataset's own path - what `BindReadOnlyPaths` does for the
              # nightly job's unit - so restic records the real paths. The mount goes with the
              # namespace when restic exits, leaving the snapshot free to delete.
              upload =
                job:
                let
                  opts = optsFor t;
                  t = lib.findFirst (t: t.name == job) null targets;
                in
                pkgs.writeShellApplication {
                  name = "backup-${name}-${job}";

                  runtimeInputs = [
                    pkgs.coreutils
                    pkgs.gnused
                    pkgs.util-linux
                  ];

                  # restic shows progress only on a terminal, and this runs in a transient unit, so
                  # `RESTIC_PROGRESS_FPS` turns it on (a line every 5 seconds) for the journal
                  # `backup <job>` follows. Not in the nightly jobs, whose logs it would fill. Each
                  # line is prefixed with the job: a `postgres` dataset's upload runs next to the
                  # cluster's.
                  text = ''
                    snapshot=$(cut -d= -f2 "$1/${job}.env")
                    mount --bind "$(readlink -f "$1/${job}")" /${t.pool}/${t.name}
                    RESTIC_PROGRESS_FPS=0.2 /run/current-system/sw/bin/restic-${job} backup --tag "$snapshot" ${
                      lib.escapeShellArgs (
                        opts.extraBackupArgs or [ ]
                        ++ retryLock
                        ++ lib.optional (
                          opts ? exclude
                        ) "--exclude-file=${pkgs.writeText "${job}-exclude" (lib.concatStringsSep "\n" opts.exclude)}"
                        ++ [ "/${t.pool}/${t.name}" ]
                      )
                    } 2>&1 | sed -u 's/^/${job}: /'
                  '';
                };
            in
            pkgs.writeShellApplication {
              name = "backup-${name}";

              runtimeInputs = [
                config.systemd.package
                pkgs.coreutils
              ];

              text = ''
                ${
                  if d != null then
                    ''
                      unit=backup-${name}-$(date +%s)-$$
                      ${lib.getExe follow} "$unit" systemd-run --wait --collect --quiet --unit "$unit" --service-type=oneshot ${lib.getExe run} "$unit"
                    ''
                  else
                    ''
                      ${lib.getExe follow} restic-backups-${name}.service systemctl start restic-backups-${name}.service
                    ''
                }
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
          # `backup <job>` / `backup --all` (the nightly run, now) and `restore <dataset> ...`
          # (root, on the host): one command each, handing off to the job's or dataset's own script
          # (`backupScript`, `restoreScript`), with fish completions for the names - and, after a
          # dataset, `--undo` and its ZFS snapshots. Run with no arguments, each lists its names.
          commands =
            let
              datasetNames = map (d: d.name) targets;
              dispatch =
                {
                  command,
                  names,
                  script,
                  what,
                  extra ? "",
                }:
                pkgs.writeShellApplication {
                  name = command;

                  runtimeInputs = [
                    config.systemd.package
                    pkgs.coreutils
                  ];

                  text = ''
                    usage() {
                      echo "usage: ${command} <${what}> ...${lib.optionalString (extra != "") " | ${command} --all"}" >&2
                      echo "${what}s: ${toString names}" >&2
                    }
                    if [ $# = 0 ] || [ "$1" = --help ] || [ "$1" = -h ]; then
                      usage
                      exit 0
                    fi
                    name=$1
                    shift
                    case $name in
                      ${extra}
                      ${lib.concatMapStrings (name: ''
                        ${lib.escapeShellArg name}) exec ${lib.getExe (script name)} "$@" ;;
                      '') names}
                      *)
                        echo "${command}: no ${what} $name" >&2
                        usage
                        exit 1
                        ;;
                    esac
                  '';
                };
              jobNames = lib.attrNames allJobs;
            in
            [
              (dispatch {
                command = "backup";

                # The nightly run (`restic-backups-daily`), now, following its log.
                extra = ''
                  --all)
                    # `systemctl start` waits for the oneshot to finish.
                    exec ${lib.getExe follow} restic-backups-daily.service systemctl start restic-backups-daily.service
                    ;;
                '';

                names = jobNames;

                # `backupScript` takes no arguments of its own.
                script =
                  name:
                  pkgs.writeShellScriptBin "backup-${name}-checked" ''
                    if [ $# != 0 ]; then echo "usage: backup ${name}" >&2; exit 1; fi
                    exec ${lib.getExe (backupScript name)}
                  '';

                what = "job";
              })
              (pkgs.writeTextDir "share/fish/vendor_completions.d/backup.fish" ''
                complete -c backup -f
                complete -c backup -n "__fish_is_nth_token 1" -a ${lib.escapeShellArg (toString (jobNames ++ [ "--all" ]))}
              '')
            ]
            ++ lib.optionals (targets != [ ]) [
              (dispatch {
                command = "restore";
                names = datasetNames;
                script = d: restoreScript (lib.findFirst (t: t.name == d) null targets);
                what = "dataset";
              })
              (pkgs.writeTextDir "share/fish/vendor_completions.d/restore.fish" ''
                function __restore_snapshots
                    switch (commandline -opc)[2]
                        ${lib.concatMapStrings (d: ''
                          case ${d.name}
                              zfs list -H -o name -t snapshot -d 1 ${d.pool}/${d.name} 2>/dev/null | string replace -r '.*@' '@'
                        '') targets}
                    end
                end
                complete -c restore -f
                complete -c restore -n "__fish_is_nth_token 1" -a ${lib.escapeShellArg (toString datasetNames)}
                complete -c restore -n "not __fish_is_nth_token 1" -a "--undo --any --backup latest (__restore_snapshots)"
              '')
            ];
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
          # `follow <unit> <command>...`: runs the command (which runs the unit and waits for it),
          # printing the unit's journal from now on, and exits as the command does. Killing the
          # follower the moment the command returned lost the run's last lines - journald hadn't
          # handed them to it yet - so it stops at a cursor and a last read prints what's left.
          # The cursor starts at the journal's newest entry, so a unit's earlier runs never show.
          follow = pkgs.writeShellApplication {
            name = "backup-follow";

            runtimeInputs = [
              config.systemd.package
              pkgs.coreutils
              pkgs.gnused
            ];

            text = ''
              unit=$1
              shift
              cursor=$(mktemp)
              follower=
              trap '[ -z "$follower" ] || kill "$follower" 2> /dev/null; rm -f "$cursor"' EXIT
              journalctl --lines 1 --output export | sed -n 's/^__CURSOR=//p' > "$cursor"
              journalctl --follow --quiet --unit "$unit" --cursor-file "$cursor" &
              follower=$!
              status=0
              "$@" || status=$?
              journalctl --sync
              # Already gone if its output was closed early (`backup ... | head`).
              kill "$follower" 2> /dev/null || true
              wait "$follower" || true
              follower=
              journalctl --quiet --no-pager --unit "$unit" --cursor-file "$cursor"
              exit "$status"
            '';
          };
          hookArray =
            name: lib.concatMapStrings (d: " [${d.name}]=${hookScript d name}") (lib.filter (d: (optsFor d) ? ${name}) targets);
          # A hook script (`backupPrepareCommand` and friends) of dataset `d`, stopping at its first
          # failure.
          hookScript = d: name: pkgs.writeShellScript "${d.name}-${name}" ("set -e\n" + (optsFor d).${name});
          jobServices = map (name: "restic-backups-${name}.service") (lib.attrNames allJobs);
          # Per-dataset locks: a backup reading a dataset holds its lock shared, a restore rewriting
          # it exclusively - so no backup uploads a half-restored dataset, and no restore changes
          # one under a backup, while backups of a dataset (the nightly one, any `backup <job>`)
          # run side by side. Locks on open files (flock), released when the holder exits however
          # it exits, so they can't go stale.
          lockDir = "${runDir}/locks";
          # Shell lines taking `mode` (`-s` shared, `-x` exclusive) locks on `jobs`' datasets -
          # waiting for them, or refusing - each held until the script exits (or `lockFds` are
          # closed).
          lockText =
            {
              jobs,
              mode,
              wait,
              what,
            }:
            ''
              mkdir -p ${lockDir}
              lockFds=()
              lockJobs=(${lib.escapeShellArgs jobs})
              for job in "''${lockJobs[@]}"; do
                exec {fd}>"${lockDir}/$job.lock"
                if ! flock ${mode} ${lib.optionalString (!wait) "-n"} "$fd"; then
                  echo "${what}: $job is being ${
                    if mode == "-x" then "backed up or restored" else "restored"
                  }, try again once it's done" >&2
                  exit 1
                fi
                lockFds+=("$fd")
              done
            '';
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
          # `restore <dataset>` (root, on the host): puts a dataset back the way a restic snapshot
          # has it. `restore <dataset> [snapshot-id]` restores that snapshot (default: the
          # latest one OF THIS DATASET - every dataset shares one repository, hence `--path`).
          # `restore <dataset> @<zfs-snapshot>` restores from one of the dataset's own ZFS snapshots
          # instead, e.g. zfs-auto-snapshot's (`zfs list -t snapshot -d 1 <pool>/<dataset>`): local,
          # every 15 minutes for the last hour, copied back with `rsync --delete` so later snapshots
          # survive (a `zfs rollback` would destroy them). zfs-auto-snapshot takes every dataset's
          # snapshot in one transaction, so a `postgres` dataset's database comes from the
          # cluster's snapshot of the same name - refused unless its `createtxg` matches. A dataset
          # with a `restoreCommand` keeps state elsewhere that only its backups copy in, so it can't.
          # `restore <dataset> --undo` rolls back to the ZFS snapshot the latest restore took first,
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
          # scratch dataset, or a clone of the cluster's ZFS snapshot from the same instant (for
          # `--undo`, the one taken with the undo snapshot). `pg-extract-db` dumps the one database
          # from it while the service still runs; once the service is stopped, the database is
          # dropped, recreated (so tables from later migrations don't survive) and loaded.
          #
          # `restoreUnits` and `units` answer different questions: `units` waits for the dataset at
          # boot, `restoreUnits` is whatever uses the data being replaced - for a database, the
          # services using that database, wherever its files are. So a dataset that holds nothing
          # but a `postgres` (authentik.nix) has no `units` but does need `restoreUnits`.
          #
          # Restores deleting files the snapshot doesn't have (restic's `--delete`, within the
          # dataset only) - a Postgres cluster restored over newer files would be corrupt - unless
          # the dataset has an `exclude`: an excluded path, like romm.nix's ROM `library/`, is
          # missing from every snapshot and would go too.
          restoreScript =
            d:
            let
              # Copies a directory over the dataset. A file is skipped only if its size and
              # modification time match to the nanosecond (`--modify-window=-1`): rsync's default
              # whole seconds would skip a same-size file rewritten within the second the snapshot
              # was taken.
              copy = from: "rsync -aHAX --numeric-ids --delete --modify-window=-1 ${from} ${path}/";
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
                pkgs.rsync
                pkgs.util-linux
              ]
              ++ lib.optional pg extractScript;

              text = ''
                if [ "$(id -u)" != 0 ]; then
                  echo "restore ${d.name}: run as root" >&2
                  exit 1
                fi
                usage() {
                  echo "usage: restore ${d.name} [--any | --backup] [<time> | latest | <restic-id> | @<zfs-snapshot>]" >&2
                  echo "       restore ${d.name} --undo" >&2
                  exit 1
                }
                # Which restore points a time (or `latest`, or the list) picks from: every local
                # snapshot and backup, or only the backups' own - the default for a dataset whose
                # backups run a prepare step first, which zfs-auto-snapshot's snapshots never had.
                only=${if opts ? backupPrepareCommand then "backup" else "any"}
                undo=false
                zfsSnapshot=""
                snapshot=""
                words=()
                while [ $# -gt 0 ]; do
                  case $1 in
                    --undo) undo=true ;;
                    --any) only=any ;;
                    --backup) only=backup ;;
                    -*) usage ;;
                    *) words+=("$1") ;;
                  esac
                  shift
                done
                # A time may be several words: `restore ${d.name} 2026-12-21 14:00`.
                point="''${words[*]}"
                if $undo && [ -n "$point" ]; then usage; fi

                # Every restore point of this dataset, oldest first, as "<unix time> <kind> <ref>":
                # its local ZFS snapshots (`snapshot`, or `backup` for a backup's own), then
                # restic backups whose snapshot is gone from the host (`download`). Undo snapshots
                # are `--undo`'s. A `postgres` dataset only has the points whose database is
                # there too: the cluster's snapshot from the same transaction, or its backup with
                # the same tag. A repository that can't be read leaves just the local points.
                points() {
                  ${lib.optionalString pg ''
                    declare -A clusterTxg=()
                    while read -r name txg; do clusterTxg[''${name#*@}]=$txg; done < <(
                      zfs list -H -p -t snapshot -o name,createtxg -d 1 ${cluster.pool}/${cluster.name}
                    )
                  ''}
                  declare -A here=()
                  while read -r name created${lib.optionalString pg " txg"}; do
                    snap=''${name#*@}
                    case $snap in pre-restore-*) continue ;; esac
                    ${lib.optionalString pg ''[ "''${clusterTxg[$snap]:-}" = "$txg" ] || continue''}
                    here[$snap]=1
                    case $snap in
                      restic-*) printf '%s backup %s\n' "''${snap#restic-}" "$snap" ;;
                      *) if [ "$only" = any ]; then printf '%s snapshot %s\n' "$created" "$snap"; fi ;;
                    esac
                  done < <(zfs list -H -p -t snapshot -o name,creation${lib.optionalString pg ",createtxg"} -d 1 ${dataset})
                  if ! backups=$(restic-${d.name} snapshots --retry-lock 2h --json --path ${path}); then
                    echo "restore ${d.name}: couldn't read the repository, so only this host's snapshots count" >&2
                    return
                  fi
                  ${lib.optionalString pg ''
                    clusterTags=$(restic-${cluster.name} snapshots --retry-lock 2h --json --path /${cluster.pool}/${cluster.name} |
                      jq -r '.[] | (.tags // [])[]')
                  ''}
                  while IFS=$'\t' read -r id tag time; do
                    if [ "$tag" = - ]; then
                      ${if pg then "continue" else ''when=$(date -d "$time" +%s)''}
                    else
                      if [ -n "''${here[$tag]:-}" ]; then continue; fi
                      ${lib.optionalString pg ''grep -qxF "$tag" <<< "$clusterTags" || continue''}
                      when=''${tag#restic-}
                    fi
                    printf '%s download %s\n' "$when" "$id"
                  done < <(jq -r '.[] | [.short_id, ((.tags // []) | map(select(startswith("restic-"))) | first // "-"), .time] | @tsv' <<< "$backups")
                }

                if ! $undo; then
                  case $point in
                    "")
                      echo "Restore points of ${path}, oldest first${
                        lib.optionalString (opts ? backupPrepareCommand) " (its backups' only, unless --any: they run a prepare step first)"
                      }:"
                      points | sort -n -k 1,1 | while read -r when kind ref; do
                        if [ "$kind" != download ]; then ref=@$ref; fi
                        printf '  %s  %-8s  %s\n' "$(date -d "@$when" '+%F %H:%M')" "$kind" "$ref"
                      done
                      echo "Restore one with: restore ${d.name} <time> (the newest point at or before it), latest, or what's on its right."
                      exit 0
                      ;;
                    @?*) zfsSnapshot=''${point#@} ;;
                    *)
                      # A restic ID if the repository knows it; otherwise a time.
                      if [[ $point =~ ^[0-9a-f]{8,64}$ ]] &&
                        restic-${d.name} snapshots --retry-lock 2h --json "$point" 2> /dev/null | jq -e 'length > 0' > /dev/null; then
                        snapshot=$point
                      else
                        if [ "$point" = latest ]; then
                          cutoff=$(date +%s)
                        elif ! cutoff=$(date -d "$point" +%s 2> /dev/null); then
                          echo "restore ${d.name}: $point isn't a time, latest, a restic ID or an @snapshot" >&2
                          exit 1
                        fi
                        chosen=$(points | sort -n -k 1,1 | awk -v cutoff="$cutoff" '$1 <= cutoff' | tail -n 1)
                        if [ -z "$chosen" ]; then
                          echo "restore ${d.name}: no restore point at or before $(date -d "@$cutoff" '+%F %T')" >&2
                          exit 1
                        fi
                        read -r when kind ref <<< "$chosen"
                        echo "restore ${d.name}: the newest restore point at or before $(date -d "@$cutoff" '+%F %T') is the $kind from $(date -d "@$when" '+%F %T')" >&2
                        if [ "$kind" = download ]; then snapshot=$ref; else zfsSnapshot=$ref; fi
                      fi
                      ;;
                  esac
                fi
                umask 077
                stamp=$(date -u +%Y%m%dT%H%M%SZ)

                # Everything that can fail on a typo or a busy repository fails here, before
                # anything is stopped or changed.
                if $undo; then
                  target=$(zfs list -H -o name -s creation -t snapshot -d 1 ${dataset} | grep '@pre-restore-[0-9]' | tail -n 1 || true)
                  if [ -z "$target" ]; then
                    echo "restore ${d.name}: no restore to undo (none in the last ${toString undoDays} days)" >&2
                    exit 1
                  fi
                  ${lib.optionalString pg ''
                    clusterTarget=${cluster.pool}/${cluster.name}@pre-restore-${d.name}-''${target##*@pre-restore-}
                    if ! zfs list -H "$clusterTarget" >/dev/null 2>&1; then
                      echo "restore ${d.name}: $clusterTarget, its database from then, is missing" >&2
                      exit 1
                    fi
                  ''}
                  prompt="Roll ${path}${lib.optionalString pg " and database ${d.postgres}"} back to $target, from before its latest restore, deleting every snapshot of ${path} taken since?"
                  retry="restore ${d.name} --undo"
                elif [ -n "$zfsSnapshot" ]; then
                  ${
                    if opts ? restoreCommand then
                      ''
                        echo "restore ${d.name}: keeps state outside ${path} that only its restic backups hold, so it can't restore from a ZFS snapshot" >&2
                        exit 1
                      ''
                    else
                      ''
                        source=${dataset}@$zfsSnapshot
                        if ! zfs list -H -t snapshot "$source" >/dev/null 2>&1; then
                          echo "restore ${d.name}: no ZFS snapshot $source (list them: zfs list -t snapshot -d 1 ${dataset})" >&2
                          exit 1
                        fi
                        ${lib.optionalString pg ''
                          clusterSource=${cluster.pool}/${cluster.name}@$zfsSnapshot
                          if ! zfs list -H -t snapshot "$clusterSource" >/dev/null 2>&1 ||
                            [ "$(zfs get -Hp -o value createtxg "$source")" != "$(zfs get -Hp -o value createtxg "$clusterSource")" ]; then
                            echo "restore ${d.name}: no $clusterSource taken at the same instant as $source, so no matching database" >&2
                            exit 1
                          fi
                        ''}
                        prompt="Overwrite ${path}${lib.optionalString pg " and database ${d.postgres}"} with ZFS snapshot $zfsSnapshot ($(zfs get -H -o value creation "$source"))?"
                        retry="restore ${d.name} @$zfsSnapshot"
                      ''
                  }
                else
                  # restic refuses a `--path` filter next to an explicit ID, so the ID is checked to
                  # be this dataset's here instead.
                  found=$(restic-${d.name} snapshots --retry-lock 2h --json "$snapshot" |
                    jq -r --arg path ${path} 'first(.[] | select(.paths == [$path])) | "\(.short_id) \(.time[0:16] | sub("T"; "_")) \((.tags // []) | map(select(startswith("restic-"))) | first // "-")"')
                  if [ -z "$found" ]; then
                    echo "restore ${d.name}: no snapshot $snapshot of ${path}" >&2
                    exit 1
                  fi
                  read -r snapshot time tag <<< "$found"
                  # The ZFS snapshot the backup was uploaded from, kept until restic forgets the
                  # backup (`restore-snapshots-prune`): the same files, without the download.
                  if ${
                    if opts ? restoreCommand then
                      "false"
                    else
                      ''[ "$tag" != - ] && zfs list -H -t snapshot ${dataset}@"$tag" >/dev/null 2>&1${lib.optionalString pg " && zfs list -H -t snapshot ${cluster.pool}/${cluster.name}@\"$tag\" >/dev/null 2>&1"}''
                  }; then
                    zfsSnapshot=$tag
                    ${lib.optionalString pg "clusterSource=${cluster.pool}/${cluster.name}@$tag"}
                    from="its local ZFS snapshot $tag"
                  else
                    ${lib.optionalString pg ''
                      clusterSnapshot=""
                      if [ "$tag" != - ]; then
                        clusterSnapshot=$(restic-${cluster.name} snapshots --retry-lock 2h --json --path /${cluster.pool}/${cluster.name} --tag "$tag" |
                          jq -r '.[0].short_id // empty')
                      fi
                      if [ -z "$clusterSnapshot" ]; then
                        echo "restore ${d.name}: snapshot $snapshot has no backup of the Postgres cluster from the same run, so no matching database" >&2
                        exit 1
                      fi
                    ''}
                    from="a download from the repository"
                  fi
                  echo "restore ${d.name}: restic snapshot $snapshot comes from $from" >&2
                  prompt="Overwrite ${path}${lib.optionalString pg " and database ${d.postgres}"} with restic snapshot $snapshot (''${time/_/ }), from $from?"
                  retry="restore ${d.name} $snapshot"
                fi
                # No backup of this dataset (or of the cluster whose database it reloads) while
                # restoring: one would upload the half-restored state as its newest snapshot.
                ${lockText {
                  jobs = [ d.name ] ++ lib.optional pg cluster.name;
                  mode = "-x";
                  wait = false;
                  what = "restore ${d.name}";
                }}
                read -rp "$prompt [y/N] " answer
                [ "$answer" = y ] || exit 1

                ${lib.optionalString pg ''
                  scratch=${cluster.pool}/restore-scratch-${d.name}-$stamp
                ''}
                files=${d.pool}/restore-scratch-${d.name}-files-$stamp
                finish() {
                  status=$?
                  ${lib.optionalString pg ''
                    if zfs list -H "$scratch" >/dev/null 2>&1; then zfs destroy -r "$scratch"; fi
                  ''}
                  if zfs list -H "$files" >/dev/null 2>&1; then zfs destroy -r "$files"; fi
                  if [ "$status" != 0 ]; then echo "restore ${d.name} failed. To try again: $retry" >&2; fi
                }
                trap finish EXIT

                ${lib.optionalString pg ''
                  # The database, dumped while the service still runs.
                  if $undo; then
                    zfs clone "$clusterTarget" "$scratch"
                  elif [ -n "$zfsSnapshot" ]; then
                    zfs clone "$clusterSource" "$scratch"
                  else
                    zfs create "$scratch"
                    restic-${cluster.name} restore --retry-lock 2h "$clusterSnapshot:/${cluster.pool}/${cluster.name}" --target "/$scratch"
                  fi
                  pg-extract-db "/$scratch" ${d.postgres} > "/$scratch/db.sql"
                ''}
                # A download goes to a scratch dataset while the services still run, and is copied
                # over once they're stopped, so they're down for the copy, not the download - unless
                # the pool hasn't room for it (restic's size of the snapshot, plus a tenth).
                inPlace=false
                if ! $undo && [ -z "$zfsSnapshot" ]; then
                  need=$(restic-${d.name} stats --retry-lock 2h --json --mode restore-size "$snapshot" | jq '.total_size')
                  if [ $(( need + need / 10 )) -lt "$(zfs get -Hp -o value available ${d.pool})" ]; then
                    zfs create "$files"
                    restic-${d.name} restore --retry-lock 2h "$snapshot:${path}" --target "/$files"
                  else
                    inPlace=true
                    echo "restore ${d.name}: no room on ${d.pool} for a copy, so restoring in place, with its services stopped for the whole download" >&2
                  fi
                fi
                if ! $undo; then
                  ${lib.optionalString (opts ? backupPrepareCommand) ''
                    ${hookScript d "backupPrepareCommand"} \
                      || echo "restore ${d.name}: couldn't capture the current state, continuing - --undo won't bring back anything kept outside ${path}" >&2
                  ''}
                  zfs snapshot ${dataset}@pre-restore-"$stamp"${lib.optionalString pg " ${cluster.pool}/${cluster.name}@pre-restore-${d.name}-\"$stamp\""}
                  echo "Took an undo snapshot. To undo this restore, even a failed one, until $(date -d '+${toString undoDays} days' +%F): restore ${d.name} --undo"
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
                elif [ -n "$zfsSnapshot" ]; then
                  # Everything, excludes included: a ZFS snapshot has the whole dataset.
                  ${copy ''${path}/.zfs/snapshot/"$zfsSnapshot"/''}
                elif ! $inPlace; then
                  # The paths `exclude` keeps out of every backup are kept as they are.
                  ${copy ''"/$files/" ${
                    lib.concatMapStringsSep " " (e: "--exclude=${lib.escapeShellArg "/${lib.removePrefix "${path}/" e}"}") (
                      opts.exclude or [ ]
                    )
                  }''}
                  zfs destroy -r "$files"
                else
                  restic-${d.name} restore --retry-lock 2h "$snapshot:${path}" --target ${path}${
                    lib.optionalString (!(opts ? exclude)) " --delete"
                  }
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
          # Waits this long for another restic process's lock on the shared repository - the
          # exclusive one `maintenance` takes for `forget --prune` and `check` - instead of failing.
          retryLock = [
            "--retry-lock"
            "2h"
          ];
          runDir = "/run/restic-zfs-snapshot";
          # `restic-zfs-snapshot take <dir> <dataset job>...` (root) snapshots those datasets as
          # `@restic-<unix time>` - one `zfs snapshot` per pool, so all of a pool's at the same
          # instant - and points each job at its snapshot in `<dir>`, a directory of the run's own:
          # `<dir>/<job>` links to it, `<dir>/<job>.env` names it. `release <dir>` deletes them.
          #
          # Restic reads a snapshot, not the live dataset: files copied while a service writes them
          # (a database mid-transaction, a file mid-save) can't be restored torn, and a
          # Postgres-backed dataset's files match the cluster's (`restoreScript`). The upload sees
          # the snapshot mounted read-only at the dataset's own path (the nightly job's
          # `BindReadOnlyPaths`, below; `backup <job>`'s own mount namespace), so restic records
          # the real paths, compares with the previous backup, and restores to the right place;
          # the snapshot's name goes to restic as a tag.
          #
          # A dataset's `backupPrepareCommand` runs just before the snapshot and its
          # `backupCleanupCommand` just after, even if the snapshot fails. A dataset whose prepare
          # step fails isn't snapshotted, so its backup fails (with no link to mount) instead of
          # uploading a snapshot of whatever state it was left in. One `take` at a time, from the
          # first hook to the last (`snapshot.lock`): two runs' hooks never interleave (one's
          # `save-on` during the other's snapshot), and each run's name is a different second.
          snapshotScript = pkgs.writeShellApplication {
            name = "restic-zfs-snapshot";

            runtimeInputs = [
              config.boot.zfs.package
              pkgs.coreutils
              pkgs.util-linux
            ];

            text = ''
              declare -A dataset=(${lib.concatMapStrings (d: " [${d.name}]=${lib.escapeShellArg "${d.pool}/${d.name}"}") targets} )
              declare -A prepare=(${hookArray "backupPrepareCommand"} )
              declare -A cleanup=(${hookArray "backupCleanupCommand"} )
              [ $# -ge 2 ] || {
                echo "usage: restic-zfs-snapshot take <dir> <dataset job>... | release <dir>" >&2
                exit 1
              }
              mode=$1
              dir=$2
              shift 2
              case $mode in
                take)
                  for job in "$@"; do
                    if [ -z "''${dataset[$job]:-}" ]; then
                      echo "restic-zfs-snapshot: $job isn't a backed-up dataset" >&2
                      exit 1
                    fi
                  done
                  mkdir -p ${runDir}
                  exec 9>${runDir}/snapshot.lock
                  flock 9
                  rm -rf "$dir"
                  mkdir -p "$dir"
                  name=restic-$(date +%s)
                  declare -A snapshots=()
                  prepared=()
                  taken=()
                  clean() {
                    for job in "''${prepared[@]}"; do
                      if [ -n "''${cleanup[$job]:-}" ]; then
                        "''${cleanup[$job]}" 9>&- || echo "restic-zfs-snapshot: $job's cleanup failed" >&2
                      fi
                    done
                    prepared=()
                  }
                  trap clean EXIT
                  for job in "$@"; do
                    prepared+=("$job")
                    if [ -n "''${prepare[$job]:-}" ] && ! "''${prepare[$job]}" 9>&-; then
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
                    ln -sfn "/''${dataset[$job]}/.zfs/snapshot/$name" "$dir/$job"
                    echo "RESTIC_ZFS_SNAPSHOT=$name" > "$dir/$job.env"
                  done
                  # The next run's snapshots get a later second, so a different name and tag.
                  while [ "restic-$(date +%s)" = "$name" ]; do sleep 0.1; done
                  ;;
                release)
                  # The snapshots stay, for restores without a download, until restic forgets their
                  # backups (`restore-snapshots-prune`); only their automounts go.
                  for env in "$dir"/*.env; do
                    [ -e "$env" ] || continue
                    job=$(basename "$env" .env)
                    umount "/''${dataset[$job]}/.zfs/snapshot/$(cut -d= -f2 "$env")" 2> /dev/null || true
                  done
                  rm -rf "$dir"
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
          # How long `restore <dataset> --undo` works: the undo snapshots are pruned after this
          # many days - the same window `pruneOpts` keeps every restic snapshot for, below.
          undoDays = 31;
        in
        # No restic jobs at all until `applicationKeyId` is real - see this file's header
        # comment. The bucket itself (`terranix`, below) is unaffected; it's a separate class,
        # not gated on this.
        lib.optionalAttrs (applicationKeyId != null) {
          environment.systemPackages = commands;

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
                extraBackupArgs = opts.extraBackupArgs or [ ] ++ retryLock;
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
                checkOpts = retryLock;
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
                ]
                ++ retryLock;

                repository = "b2:${bucket}:/";
                runCheck = true;
                timerConfig = null;
              };
            };

          systemd = {
            # restic's own module doesn't order its generated services against anything - each
            # backed-up dataset's own zfs-dataset-<pool>-<name>.service (zfs.nix) must exist before
            # that dataset's own restic-backups-<name>.service runs. Everything else - snapshots
            # before the jobs, released after them, `maintenance` (whose EXCLUSIVE repository lock
            # would conflict with a backup still using the shared one) last - is sequenced by the
            # nightly run's own script (`restic-backups-daily`), not by unit ordering. Only that
            # run starts these units: `backup <job>` uploads from its own process instead.
            services =
              lib.listToAttrs (
                map (
                  d:
                  lib.nameValuePair "restic-backups-${d.name}" {
                    after = [ "zfs-dataset-${d.pool}-${d.name}.service" ];
                    requires = [ "zfs-dataset-${d.pool}-${d.name}.service" ];

                    # Both fail the job when its run didn't snapshot its dataset.
                    serviceConfig = {
                      BindReadOnlyPaths = [ "${runDir}/nightly/${d.name}:/${d.pool}/${d.name}" ];

                      EnvironmentFile = lib.mkForce [
                        config.age.secrets.${envSecretName}.path
                        "${runDir}/nightly/${d.name}.env"
                      ];
                    };
                  }
                ) targets
              )
              // {
                # The nightly run, from a single shared timer (`restic-backups-daily.timer`, not one
                # per restic job - see `timerConfig = null` above): snapshots every backed-up dataset
                # at one instant into its own `nightly` directory, runs every job at once, releases
                # the snapshots, then runs `maintenance` whether or not the jobs succeeded, so
                # cleanup and verification still happen for whatever did. It holds every dataset's
                # lock shared until the jobs are done (waiting out a restore in progress), runs
                # alongside any `backup <job>`, and fails if any job (or `maintenance`) did.
                #
                # `restartIfChanged = false`: it runs for as long as the backups do, and a switch
                # restarting it mid-run would release the snapshots under the running jobs. A
                # oneshot has no start timeout, and goes back to `inactive` when done, so the timer
                # fires again the next night.
                restic-backups-daily = {
                  description = "Snapshot every backed-up dataset, back them all up, then run maintenance";
                  restartIfChanged = false;

                  serviceConfig = {
                    ExecStart = lib.getExe (
                      pkgs.writeShellApplication {
                        name = "restic-backups-daily";

                        runtimeInputs = [
                          config.systemd.package
                          pkgs.coreutils
                          pkgs.util-linux
                        ]
                        ++ lib.optional (targets != [ ]) snapshotScript;

                        text = ''
                          ${lockText {
                            jobs = map (d: d.name) targets;
                            mode = "-s";
                            wait = true;
                            what = "restic-backups-daily";
                          }}
                          ${lib.optionalString (targets != [ ]) ''
                            trap 'restic-zfs-snapshot release ${runDir}/nightly' EXIT
                            restic-zfs-snapshot take ${runDir}/nightly ${lib.escapeShellArgs (map (d: d.name) targets)}
                          ''}
                          failed=0
                          systemctl start ${lib.escapeShellArgs jobServices} || failed=1
                          ${lib.optionalString (targets != [ ]) "restic-zfs-snapshot release ${runDir}/nightly"}
                          for fd in "''${lockFds[@]}"; do exec {fd}>&-; done
                          systemctl start restic-backups-maintenance.service || failed=1
                          exit "$failed"
                        '';
                      }
                    );

                    Type = "oneshot";
                  };
                };
              }
              // lib.optionalAttrs (targets != [ ]) {
                # The undo snapshots `restore <dataset>` takes (above) aren't named like
                # zfs-auto-snapshot's own, so nothing else ever deletes them, and one pins every
                # block the dataset had then. Nor `restic-zfs-snapshot`'s, which stay while restic
                # has their backups (`pruneOpts` decides how long) so restores skip the download:
                # one goes once restic has no backup of its dataset with its tag - forgotten, or
                # never finished. Only those older than a day (by the time in their name, the
                # instant they were taken), so not one a backup still uploads.
                # If the repository can't be read, none of them go.
                restore-snapshots-prune = {
                  description = "Delete restore <dataset> undo snapshots older than ${toString undoDays} days, and backup snapshots restic no longer has";

                  path = [
                    config.boot.zfs.package
                    pkgs.jq
                  ];

                  script = ''
                    # A failed listing stops here, rather than reading as no backups at all.
                    set -o pipefail
                    now=$(date +%s)
                    # "<path> <tag>" for every restic backup in the repository every dataset shares.
                    backups=$(/run/current-system/sw/bin/restic-${(lib.head targets).name} snapshots --no-lock --json |
                      jq -r '.[] | .paths[0] as $path | (.tags // [])[] | "\($path) \(.)"')
                    for dataset in ${lib.escapeShellArgs (map (d: "${d.pool}/${d.name}") targets)}; do
                      zfs list -H -p -o name,creation -t snapshot -d 1 "$dataset" |
                        while read -r name created; do
                          if { [[ $name == *@pre-restore-* ]] && [ "$created" -lt $(( now - ${toString undoDays} * 24 * 60 * 60 )) ]; } ||
                            { [[ $name == *@restic-* ]] && [ "''${name##*@restic-}" -lt $(( now - 24 * 60 * 60 )) ] &&
                              ! grep -qxF "/$dataset ''${name#*@}" <<< "$backups"; }; then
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

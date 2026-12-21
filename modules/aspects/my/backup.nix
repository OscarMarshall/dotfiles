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
          # `restic-backups-<job>.service` the nightly timer starts, so the same dump, backup and
          # cleanup - following its log, and failing if the backup does. Ctrl-C only stops
          # watching; the backup carries on.
          backupScript =
            name:
            let
              unit = "restic-backups-${name}.service";
            in
            pkgs.writeShellApplication {
              name = "backup-${name}";
              runtimeInputs = [ config.systemd.package ];

              text = ''
                journalctl --follow --lines 0 --unit ${unit} &
                trap 'kill $!' EXIT
                systemctl start ${unit}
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
          datasetJobs = lib.listToAttrs (
            map (
              d:
              lib.nameValuePair d.name (
                {
                  paths = [ "/${d.pool}/${d.name}" ];
                }
                // removeAttrs (optsFor d) [
                  "restoreCommand"
                  "restoreUnits"
                ]
              )
            ) targets
          );
          jobServices = map (name: "restic-backups-${name}.service") (lib.attrNames allJobs);
          # `backup` is either an attrset or a `{ config, pkgs, ... }: {...}` function returning restic
          # job option overrides - the same deferred-value pattern
          # minecraft-servers.nix uses for `worlds.<name>.server`, needed here because `dataset`
          # is plain data assembled before `pkgs` exists at an owning aspect's own call site.
          optsFor =
            d:
            let
              clashes = lib.intersectLists (lib.attrNames own) (lib.attrNames helpers);
              helpers =
                assert lib.assertMsg (!(d ? postgres && d ? sqlite)) "my.backup: dataset ${d.name} sets both `postgres` and `sqlite`";
                lib.optionalAttrs (d ? postgres) (postgresOpts d) // lib.optionalAttrs (d ? sqlite) (sqliteOpts d);
              own =
                if lib.isFunction (d.backup or null) then
                  d.backup { inherit config pkgs; }
                else if lib.isAttrs (d.backup or null) then
                  d.backup
                else
                  { };
            in
            assert lib.assertMsg (
              clashes == [ ]
            ) "my.backup: dataset ${d.name} sets `postgres`/`sqlite` and its own ${lib.concatStringsSep ", " clashes}";
            helpers // own;
          # A dataset's `postgres` (a database name) dumps that database into
          # `<dataset>/.backup/db.sql` before each backup, removes the dump after, and loads it back
          # in `restore-<dataset>`. `umask 077` first: the redirect is opened by this root shell, not
          # by the sudo'd pg_dump, so without it the dump - the whole database - would be readable
          # by anyone on the box while it exists. The restore starts from a fresh, empty database,
          # so nothing newer than the dump (a later migration's tables) survives, and gives it to
          # the role of the same name - which must already own it, checked here.
          # `--quiet --output=/dev/null` keeps the load from printing a line per statement in the
          # dump; errors go to stderr and still show.
          postgresOpts =
            d:
            let
              db = d.postgres;
              dir = "/${d.pool}/${d.name}/.backup";
              run = "${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin";
            in
            assert lib.assertMsg
              (lib.any (u: u.name == db && (u.ensureDBOwnership or false)) config.services.postgresql.ensureUsers)
              "my.backup: dataset ${d.name}'s database ${db} must be owned by a role of the same name (services.postgresql.ensureUsers with ensureDBOwnership)";
            {
              backupCleanupCommand = "rm -f ${dir}/db.sql";

              backupPrepareCommand = ''
                umask 077
                mkdir -p ${dir}
                ${run}/pg_dump ${db} > ${dir}/db.sql
              '';

              # Checked before `dropdb`, so a snapshot without a dump leaves the database alone.
              restoreCommand = ''
                if [ ! -s ${dir}/db.sql ]; then
                  echo "${dir}/db.sql is missing or empty: this snapshot has no dump of ${db}" >&2
                  exit 1
                fi
                ${run}/dropdb --if-exists --force ${db}
                ${run}/createdb -O ${db} ${db}
                ${run}/psql --quiet --output=/dev/null --single-transaction -v ON_ERROR_STOP=1 -d ${db} < ${dir}/db.sql
              '';
            };
          # `restore-<dataset>` (root, on the host): puts a dataset back the way a restic snapshot
          # has it. `restore-<dataset> [snapshot-id]` restores that snapshot (default: the
          # latest one OF THIS DATASET - every dataset shares one repository, hence `--path`).
          # `restore-<dataset> --undo` rolls back to the ZFS snapshot the latest restore took first,
          # then deletes it, so a second `--undo` takes back the restore before that one.
          # `restore-snapshots-prune` (below) deletes those snapshots after `undoDays`.
          #
          # It checks the snapshot exists and no backup of this repository is running, then pauses
          # the nightly backups. Before restoring, it runs the dataset's own `backupPrepareCommand`
          # (best effort - the thing being restored may be what's broken), snapshots the dataset
          # (so that undo snapshot also holds a dump of any database that lives outside the
          # dataset) and runs `backupCleanupCommand`. Then it stops `restoreUnits` (default: the
          # dataset's `units`), restores the files in place, runs `restoreCommand` (loads the dumps
          # back - the inverse of `backupPrepareCommand`), runs `backupCleanupCommand` again and
          # starts again only the units that were running.
          #
          # `restoreUnits` and `units` answer different questions: `units` waits for the dataset at
          # boot, `restoreUnits` is whatever uses the data being replaced - for a database, the
          # services using that database, wherever its files are. So a dataset that only holds a
          # backup copy of state kept elsewhere (authentik.nix's Postgres dump, headscale.nix's
          # SQLite copy) has no `units` but does need `restoreUnits`.
          #
          # Restores over the live files without deleting extra ones (no `--delete`): an excluded
          # path, like romm.nix's ROM `library/`, is missing from every snapshot and would go too.
          restoreScript =
            d:
            let
              dataset = lib.escapeShellArg "${d.pool}/${d.name}";
              hook = name: text: pkgs.writeShellScript "${d.name}-${name}" text;
              opts = optsFor d;
              path = "/${d.pool}/${d.name}";
              # `restoreCommand` stops at its first failure, leaving the units stopped for a look.
              runHook =
                name:
                lib.optionalString (opts ? ${name})
                  "${hook name (lib.optionalString (name == "restoreCommand") "set -euo pipefail\n" + opts.${name})}\n";
              # A bare name is a service; a suffixed one (nextcloud.nix's `nextcloud-cron.timer`) is kept.
              units = map (unit: if lib.hasInfix "." unit then unit else "${unit}.service") (opts.restoreUnits or d.units or [ ]);
            in
            pkgs.writeShellApplication {
              name = "restore-${d.name}";

              runtimeInputs = [
                config.boot.zfs.package
                config.systemd.package
                pkgs.coreutils
                pkgs.gnugrep
                pkgs.jq
              ];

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

                # Everything that can fail on a typo or a busy repository fails here, before
                # anything is stopped or changed.
                if $undo; then
                  target=$(zfs list -H -o name -s creation -t snapshot -d 1 ${dataset} | grep @pre-restore- | tail -n 1 || true)
                  if [ -z "$target" ]; then
                    echo "restore-${d.name}: no restore to undo (none in the last ${toString undoDays} days)" >&2
                    exit 1
                  fi
                  prompt="Roll ${path} back to $target, from before its latest restore, deleting every snapshot of it taken since?"
                  retry="restore-${d.name} --undo"
                else
                  # `latest` pinned to an ID now: a nightly backup after a failed restore would make
                  # `latest` the half-restored state, so a retry has to name this one.
                  found=$(restic-${d.name} snapshots --json --path ${lib.escapeShellArg path} "$snapshot" |
                    jq -r '.[0] | "\(.short_id) \(.time[0:16] | sub("T"; " "))"')
                  snapshot=''${found%% *}
                  prompt="Overwrite ${path} (and anything restored from it) with restic snapshot $found?"
                  retry="restore-${d.name} $snapshot"
                fi
                for job in restic-backups-${d.name}.service restic-backups-maintenance.service; do
                  if systemctl is-active -q "$job"; then
                    echo "restore-${d.name}: $job is running, try again once it's done" >&2
                    exit 1
                  fi
                done
                read -rp "$prompt [y/N] " answer
                [ "$answer" = y ] || exit 1

                # A nightly backup mid-restore would overwrite the restored dumps and upload the
                # half-restored dataset as its newest snapshot. `Persistent` catches up on start.
                finish() {
                  status=$?
                  systemctl start restic-backups-daily.timer
                  if [ "$status" != 0 ]; then echo "restore-${d.name} failed. To try again: $retry" >&2; fi
                }
                systemctl stop restic-backups-daily.timer
                trap finish EXIT

                if ! $undo; then
                  ${lib.optionalString (opts ? backupPrepareCommand) ''
                    ${hook "backupPrepareCommand" opts.backupPrepareCommand} \
                      || echo "restore-${d.name}: couldn't capture the current state, continuing - --undo won't bring back anything kept outside ${path} (like its database)" >&2
                  ''}
                  zfs snapshot ${dataset}@pre-restore-"$(date -u +%Y%m%dT%H%M%SZ)"
                  echo "Took an undo snapshot. To undo this restore, even a failed one, until $(date -d '+${toString undoDays} days' +%F): restore-${d.name} --undo"
                  # The snapshot holds those copies now. Left in place, any the restic snapshot
                  # lacks would survive the restore and be loaded back as if they came from it.
                  ${runHook "backupCleanupCommand"}
                fi

                units=(${lib.escapeShellArgs units})
                running=()
                for unit in "''${units[@]}"; do
                  if systemctl is-active -q "$unit"; then running+=("$unit"); fi
                done
                if [ ''${#units[@]} -gt 0 ]; then systemctl stop "''${units[@]}"; fi

                if $undo; then
                  zfs rollback -r "$target"
                else
                  restic-${d.name} restore "$snapshot" --path ${lib.escapeShellArg path} --target /
                fi
                ${runHook "restoreCommand"}${runHook "backupCleanupCommand"}
                # Only once its state is back in place: a failed undo keeps it, to try again.
                if $undo; then zfs destroy "$target"; fi
                if [ ''${#running[@]} -gt 0 ]; then systemctl start "''${running[@]}"; fi

                if $undo; then echo "Undone."; else echo "Restored."; fi
              '';
            };
          # A dataset's `sqlite` (the user its databases belong to) backs up every SQLite database in
          # it (`*.db`, `*.sqlite`, `*.sqlite3`) with SQLite's own online backup into
          # `.backup/<path>.bak`, and leaves the live files (and their -wal/-shm/-journal) out:
          # restic copies files straight off the live dataset, and a database copied mid-write can
          # restore torn. sqlite3 runs as that user, so any -shm file it creates stays openable by
          # the service. `.timeout` waits for a writer instead of failing the run - a database not
          # in WAL mode is locked while it's written. `restore-<dataset>` copies each `.bak` back
          # over its database (`cp -p` keeps that user's ownership), with no stale WAL left beside
          # it for SQLite to replay.
          sqliteOpts =
            d:
            let
              dir = "/${d.pool}/${d.name}";
            in
            {
              backupCleanupCommand = "rm -rf ${dir}/.backup";

              backupPrepareCommand = "${pkgs.util-linux}/bin/runuser -u ${d.sqlite} -- ${pkgs.writeShellScript "sqlite-backup-${d.name}" ''
                set -euo pipefail
                umask 077
                cd ${dir}
                rm -rf .backup
                find . -path ./.backup -prune -o -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -print |
                  while read -r db; do
                    mkdir -p ".backup/$(dirname "$db")"
                    ${pkgs.sqlite}/bin/sqlite3 -cmd '.timeout 5000' "$db" ".backup '.backup/$db.bak'"
                  done
              ''}";

              exclude = [
                "*.db"
                "*.db-*"
                "*.sqlite"
                "*.sqlite-*"
                "*.sqlite3"
                "*.sqlite3-*"
              ];

              restoreCommand = ''
                cd ${dir}/.backup
                find . -type f -name '*.bak' -print |
                  while read -r bak; do
                    db="${dir}/''${bak%.bak}"
                    rm -f "$db-wal" "$db-shm" "$db-journal"
                    cp -p "$bak" "$db"
                  done
              '';
            };
          stageServices = jobServices ++ [ "restic-backups-maintenance.service" ];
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
                "sqlite"
              ];
            in
            assert lib.assertMsg (lib.all (d: !(lib.isBool (d.backup or { }))) dataset)
              "my.backup: `backup = true/false` is gone - every dataset with auto-snapshots is backed up (see zfs.nix's `autoSnapshot`); `backup` only carries settings now";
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
          environment.systemPackages = map restoreScript targets ++ map backupScript (lib.attrNames allJobs);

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
            # a dataset backup still using the shared one. No ordering is needed BETWEEN the four
            # dataset backups themselves - only `maintenance` needs the exclusive lock, so they're
            # free to run concurrently against each other.
            #
            # Plain `after` (no `requires`) so one dataset's backup failing doesn't stop
            # `maintenance` from still running (or block sibling datasets from being requested) -
            # cleanup/verification should still happen for whatever DID succeed.
            services =
              lib.listToAttrs (
                map (
                  d:
                  lib.nameValuePair "restic-backups-${d.name}" {
                    after = [ "zfs-dataset-${d.pool}-${d.name}.service" ];
                    requires = [ "zfs-dataset-${d.pool}-${d.name}.service" ];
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

                  wants = stageServices;
                };

                restic-backups-maintenance.after = jobServices;

                # The undo snapshots `restore-<dataset>` takes (above) aren't named like
                # zfs-auto-snapshot's own, so nothing else ever deletes them, and one pins every
                # block the dataset had then.
                restore-snapshots-prune = {
                  description = "Delete restore-<dataset> undo snapshots older than ${toString undoDays} days";
                  path = [ config.boot.zfs.package ];

                  script = ''
                    cutoff=$(( $(date +%s) - ${toString undoDays} * 24 * 60 * 60 ))
                    for dataset in ${lib.escapeShellArgs (map (d: "${d.pool}/${d.name}") targets)}; do
                      zfs list -H -p -o name,creation -t snapshot -d 1 "$dataset" |
                        while read -r name created; do
                          if [[ $name == *@pre-restore-* ]] && [ "$created" -lt "$cutoff" ]; then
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

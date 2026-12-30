# Drives harmony's real generated `backup <job>` and `restore <dataset>` scripts (my.backup,
# backup.nix) against real ZFS and Postgres in a VM, with a local restic repository standing in for
# B2: two backups of the same datasets at once, each from its own atomic snapshots; Ctrl-C on
# `backup <job>` only detaching; a restore by snapshot ID (files and database from the same
# instant), its `--undo`, a whole-cluster restore; a restore from a ZFS snapshot (and refusing a
# cluster snapshot from another instant); a restore refusing while a backup of its dataset runs; and the nightly run (`restic-backups-daily`'s own script) over every harmony dataset.
#
# The VM's own stand-ins: a pool named like harmony's, holding every dataset harmony backs up (empty
# but Paperless's and Postgres's), Postgres with the same extensions, units named like the ones the
# restore scripts stop and start, a `maintenance` that only records it ran, and a restic job per
# harmony job - with harmony's own backup arguments and snapshot mounts, so the nightly run's
# directory is checked against what the jobs read - whose `restic` waits while /run/hold exists, to
# hold a backup mid-upload. logseq's hook stops a unit the VM doesn't have, so it fails, which leaves
# that dataset unbacked-up while the rest go on, as on a host.
{ config, ... }: {
  perSystem =
    { lib, pkgs, ... }:
    let
      # harmony's own ensure scripts for datasets with `user`/`group` (zfs.nix): `home-assistant`
      # without `groupWritable`, `paperless` with it.
      ensureHomeAssistant = pkgs.writeShellScriptBin "ensure-home-assistant" "exec ${harmony.systemd.services.zfs-dataset-metalminds-home-assistant.serviceConfig.ExecStart}";
      ensurePaperless = pkgs.writeShellScriptBin "ensure-paperless" "exec ${harmony.systemd.services.zfs-dataset-metalminds-paperless.serviceConfig.ExecStart}";
      ensurePlex = pkgs.writeShellScriptBin "ensure-plex" "exec ${harmony.systemd.services.zfs-dataset-metalminds-plex.serviceConfig.ExecStart}";
      harmony = config.flake.nixosConfigurations.harmony.config;
      # Every restic job harmony's nightly run starts, but `maintenance`.
      jobs = removeAttrs harmony.services.restic.backups [ "maintenance" ];
      nightly = pkgs.writeShellScriptBin "harmony-nightly" "exec ${harmony.systemd.services.restic-backups-daily.serviceConfig.ExecStart}";
      script =
        name: lib.findFirst (p: (p.name or "") == name) (throw "no ${name} on harmony") harmony.environment.systemPackages;
    in
    {
      checks.harmony-backups = pkgs.testers.runNixOSTest {
        name = "harmony-backups";

        nodes.machine = {
          boot = {
            supportedFilesystems = [ "zfs" ];
            zfs.forceImportRoot = false;
          };

          environment.systemPackages =
            map script [
              "backup"
              "backup.fish"
              "restore"
              "restore.fish"
            ]
            ++ [
              ensureHomeAssistant
              ensurePaperless
              ensurePlex
              nightly
              pkgs.jq
            ];

          networking.hostId = "8425e349";

          services = {
            postgresql = {
              enable = true;
              package = pkgs.postgresql_19;
              dataDir = "/metalminds/postgresql/19";

              ensureDatabases = [
                "paperless"
                "romm"
              ];

              ensureUsers = [
                {
                  ensureDBOwnership = true;
                  name = "paperless";
                }
                {
                  ensureDBOwnership = true;
                  name = "romm";
                }
              ];

              extensions = ps: [
                ps.pgvector
                ps.vectorchord
              ];

              settings.shared_preload_libraries = "vchord.so";
            };

            restic.backups = lib.mapAttrs (_: job: {
              inherit (job) extraBackupArgs paths;

              package = pkgs.writeShellScriptBin "restic" ''
                if [ "$1" = backup ]; then while [ -e /run/hold ]; do sleep 0.2; done; fi
                exec ${lib.getExe pkgs.restic} "$@"
              '';

              initialize = true;
              passwordFile = "${pkgs.writeText "restic-password" "test"}";
              repository = "/var/lib/restic-repo";
              timerConfig = null;
            }) jobs;
          };

          systemd = {
            # `restore romm` stops these too (its `restoreUnits`). Neither fires during the test.
            paths.romm-igir.pathConfig.PathChanged = "/run/romm-igir-test-trigger";

            services =
              lib.genAttrs
                [
                  "paperless-consumer"
                  "paperless-scheduler"
                  "paperless-task-queue"
                  "paperless-web"
                  # What `restore romm` stops: a dataset with `exclude`s, and a `postgres` one.
                  "romm"
                  "romm-igir"
                  "romm-scan-worker"
                  "romm-scheduler"
                  "romm-streaming-worker"
                  "romm-watcher"
                  "romm-worker"
                ]
                (_: {
                  after = [ "postgresql.target" ];
                  requires = [ "postgresql.target" ];
                  serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
                })
              // lib.mapAttrs' (
                name: _:
                lib.nameValuePair "restic-backups-${name}" {
                  serviceConfig = {
                    inherit (harmony.systemd.services."restic-backups-${name}".serviceConfig) BindReadOnlyPaths;

                    # Without harmony's B2 credentials.
                    EnvironmentFile =
                      lib.filter (lib.hasPrefix "/run/restic-zfs-snapshot/")
                        harmony.systemd.services."restic-backups-${name}".serviceConfig.EnvironmentFile;
                  };
                }
              ) jobs
              // {
                # Started by the test, once the pool exists.
                postgresql.wantedBy = lib.mkForce [ ];

                # A stand-in for `backup --all` to start; the nightly subtest runs the real script.
                restic-backups-daily = {
                  script = "sleep 2; echo daily-done; touch /run/daily-ran";
                  serviceConfig.Type = "oneshot";
                };

                restic-backups-maintenance.serviceConfig = {
                  ExecStart = "${pkgs.coreutils}/bin/touch /run/maintenance-ran";
                  Type = "oneshot";
                };

                restore-snapshots-prune = {
                  inherit (harmony.systemd.services.restore-snapshots-prune) path script;
                  serviceConfig.Type = "oneshot";
                };
              };

            targets.postgresql.wantedBy = lib.mkForce [ ];
            timers.romm-igir.timerConfig.OnActiveSec = "1d";
          };

          # The owners of harmony's `home-assistant`, `paperless` and `plex` datasets, for their ensure
          # scripts.
          users = {
            groups = {
              hass = { };
              paperless = { };
              plex = { };
            };

            users = {
              hass = {
                group = "hass";
                isSystemUser = true;
              };

              paperless = {
                group = "paperless";
                isSystemUser = true;
              };

              plex = {
                group = "plex";
                isSystemUser = true;
              };
            };
          };

          virtualisation = {
            emptyDiskImages = [ 4096 ];
            memorySize = 3072;
          };
        };

        testScript = ''
          def psql(db, sql):
              return machine.succeed(f"sudo -u postgres psql -Atq -d {db} -c \"{sql}\"").strip()

          def state(expected):
              assert machine.succeed("cat /metalminds/paperless/file").strip() == expected
              assert psql("paperless", "select v from t") == expected, psql("paperless", "select v from t")

          def write(v):
              machine.succeed(f"echo {v} > /metalminds/paperless/file")
              psql("paperless", f"update t set v = '{v}'")

          machine.wait_for_unit("multi-user.target")
          machine.succeed(
              "zpool create -O mountpoint=/metalminds metalminds /dev/vdb",
              "zfs create metalminds/paperless",
          *[f"zfs create metalminds/{name}" for name in ${
            builtins.toJSON (
              lib.filter (
                n:
                !(lib.elem n [
                  "paperless"
                  "postgresql"
                ])
              ) (lib.attrNames jobs)
            )
          }],
              "zfs create -o recordsize=16K -o special_small_blocks=16K metalminds/postgresql",
              "install -d -o postgres -g postgres -m 700 /metalminds/postgresql/19",
              "systemctl start postgresql.target paperless-web paperless-consumer paperless-scheduler paperless-task-queue",
          )
          psql("paperless", "create extension vchord cascade")
          psql("paperless", "create table t (v text, e vector(3))")
          psql("paperless", "alter table t owner to paperless")
          psql("paperless", "insert into t values ('v1', '[1,2,3]')")
          psql("paperless", "create index on t using vchordrq (e vector_l2_ops)")
          machine.succeed("echo v1 > /metalminds/paperless/file")
          machine.succeed("restic-paperless init")

          def run_dirs():
              return machine.succeed("ls -d /run/restic-zfs-snapshot/backup-paperless-* 2>/dev/null || true").split()

          def env(d, job):
              return machine.succeed(f"cut -d= -f2 {d}/{job}.env").strip()

          with subtest("two runs at once: own snapshots, one instant each, distinct tags; Ctrl-C only detaches"):
              machine.succeed("touch /run/hold")
              machine.succeed("systemd-run --unit=client $(command -v backup) paperless")
              machine.wait_until_succeeds("ls /run/restic-zfs-snapshot/backup-paperless-*/postgresql.env", timeout=60)
              [d1] = run_dirs()
              name1 = env(d1, "paperless")
              assert name1 == env(d1, "postgresql")
              txg = machine.succeed(f"zfs get -H -o value createtxg metalminds/paperless@{name1} metalminds/postgresql@{name1}").split()
              assert txg[0] == txg[1], txg
              write("v2")
              machine.succeed("echo extra > /metalminds/paperless/extra")
              # A second backup of the same datasets runs alongside, from its own snapshots.
              machine.succeed("systemd-run --unit=client2 $(command -v backup) paperless")
              machine.wait_until_succeeds("[ $(ls -d /run/restic-zfs-snapshot/backup-paperless-*/postgresql.env | wc -l) = 2 ]", timeout=60)
              [d2] = [d for d in run_dirs() if d != d1]
              name2 = env(d2, "paperless")
              assert name2 != name1, (name1, name2)
              # Ctrl-C on the first client: only the watching stops.
              machine.succeed("systemctl kill -s INT client")
              machine.wait_until_fails("systemctl is-active client")
              machine.succeed(f"zfs list metalminds/paperless@{name1}")
              machine.succeed("rm /run/hold")
              machine.wait_until_fails("ls -d /run/restic-zfs-snapshot/backup-paperless-* 2>/dev/null | grep -q .", timeout=120)
              machine.wait_until_fails("systemctl is-active client2")
              # Both runs' snapshots stay, for restores without a download.
              for name in [name1, name2]:
                  machine.succeed(f"zfs list -H metalminds/paperless@{name} metalminds/postgresql@{name}")
              for name, expected in [(name1, "v1"), (name2, "v2")]:
                  sid = machine.succeed(f"restic-paperless snapshots --json --path /metalminds/paperless --tag {name} | jq -r '.[0].short_id'").strip()
                  out = machine.succeed(f"restic-paperless dump {sid} /metalminds/paperless/file").strip()
                  assert out == expected, (name, out)
                  assert machine.succeed(f"restic-postgresql snapshots --json --path /metalminds/postgresql --tag {name} | jq length").strip() == "1"
              sid1 = machine.succeed(f"restic-paperless snapshots --json --path /metalminds/paperless --tag {name1} | jq -r '.[0].short_id'").strip()
              machine.fail(f"restic-paperless dump {sid1} /metalminds/paperless/extra")

          with subtest("restore paperless: files and database from the backup's local snapshot, extra files gone"):
              out = machine.succeed(f"echo y | restore paperless {sid1} 2>&1")
              assert f"from its local ZFS snapshot {name1}" in out, out
              state("v1")
              machine.fail("test -e /metalminds/paperless/extra")
              machine.succeed("systemctl is-active paperless-web paperless-consumer paperless-scheduler paperless-task-queue postgresql")
              assert psql("paperless", "select count(*) from pg_indexes where tablename = 't'") == "1"
              machine.fail("zfs list -H -o name | grep restore-scratch")

          with subtest("restore paperless --undo: back to before the restore"):
              machine.succeed("echo y | restore paperless --undo >&2")
              state("v2")
              machine.succeed("test -e /metalminds/paperless/extra")
              machine.fail("zfs list -H -t snapshot -o name | grep pre-restore")

          with subtest("restore paperless without the local snapshot: downloaded beside the running services, then copied"):
              machine.succeed(f"zfs destroy metalminds/paperless@{name1}", f"zfs destroy metalminds/postgresql@{name1}")
              out = machine.succeed(f"echo y | restore paperless {sid1} 2>&1")
              assert "from a download from the repository" in out, out
              state("v1")
              machine.fail("test -e /metalminds/paperless/extra")
              machine.succeed("systemctl is-active paperless-web paperless-consumer paperless-scheduler paperless-task-queue postgresql")
              machine.fail("zfs list -H -o name | grep restore-scratch")
              machine.succeed("echo y | restore paperless --undo >&2")
              state("v2")

          with subtest("backup paperless, then restore postgresql: the whole cluster, apps restarted"):
              write("v3")
              out = machine.succeed("backup paperless | tee /dev/stderr")
              # Both uploads' restic output reaches the terminal, each line marked with its job.
              # Its last lines too, which come after the unit has finished, and each only once.
              for job in ["paperless", "postgresql"]:
                  assert out.count(f"{job}: snapshot ") == 1, (job, out)
              write("v4")
              machine.succeed("echo y | restore postgresql latest >&2")
              assert psql("paperless", "select v from t") == "v3"
              machine.succeed("systemctl is-active postgresql paperless-web paperless-consumer")

          with subtest("a restore refuses while a backup of its dataset runs, and changes nothing"):
              machine.succeed("touch /run/hold")
              machine.succeed("systemd-run --unit=client3 --collect $(command -v backup) paperless")
              machine.wait_until_succeeds("ls /run/restic-zfs-snapshot/backup-paperless-*/paperless.env", timeout=60)
              snaps = "zfs list -H -t snapshot -o name | grep -v @restic-"
              before = machine.succeed("cat /metalminds/paperless/file") + psql("paperless", "select v from t") + machine.succeed(snaps)
              out = machine.fail("echo y | restore paperless latest 2>&1")
              assert "is being backed up or restored" in out, out
              assert before == machine.succeed("cat /metalminds/paperless/file") + psql("paperless", "select v from t") + machine.succeed(snaps)
              machine.succeed("rm /run/hold")
              machine.wait_until_fails("systemctl is-active client3", timeout=120)
              machine.fail("ls -d /run/restic-zfs-snapshot/backup-paperless-* 2>/dev/null | grep -q .")

          with subtest("restore romm by download: what the backup lacks goes, its excluded paths stay as they are"):
              machine.succeed(
                  "systemctl start romm romm-scan-worker romm-scheduler romm-streaming-worker romm-watcher romm-worker",
                  "mkdir -p /metalminds/romm/library /metalminds/romm/assets",
                  "echo rom > /metalminds/romm/library/game.rom",
                  "echo s1 > /metalminds/romm/assets/save",
              )
              machine.succeed("backup romm >&2")
              tag = machine.succeed("zfs list -H -o name -s creation -t snapshot -d 1 metalminds/romm | grep @restic- | tail -n 1").strip().split("@")[1]
              rid = machine.succeed(f"restic-romm snapshots --json --path /metalminds/romm --tag {tag} | jq -r '.[0].short_id'").strip()
              machine.fail(f"restic-romm dump {rid} /metalminds/romm/library/game.rom")  # excluded from the backup
              machine.succeed(f"zfs destroy metalminds/romm@{tag}", f"zfs destroy metalminds/postgresql@{tag}")
              machine.succeed(
                  "echo s2 > /metalminds/romm/assets/save",
                  "echo extra > /metalminds/romm/extra",
                  "echo rom2 > /metalminds/romm/library/new.rom",
              )
              out = machine.succeed(f"echo y | restore romm {rid} 2>&1")
              assert "from a download from the repository" in out, out
              assert machine.succeed("cat /metalminds/romm/assets/save").strip() == "s1"
              machine.fail("test -e /metalminds/romm/extra")
              # In no backup, so kept exactly as they were: the old ROM and the new one.
              assert machine.succeed("cat /metalminds/romm/library/game.rom").strip() == "rom"
              assert machine.succeed("cat /metalminds/romm/library/new.rom").strip() == "rom2"
              machine.succeed("systemctl is-active romm romm-worker postgresql")
              machine.fail("zfs list -H -o name | grep restore-scratch")

          with subtest("restore paperless @zfs-snapshot: files and database from one instant, later snapshots kept"):
              write("z1")
              # Both in one transaction, as zfs-auto-snapshot takes them.
              machine.succeed("zfs snapshot metalminds/paperless@zfs-auto-snap_frequent-t metalminds/postgresql@zfs-auto-snap_frequent-t")
              write("z2")
              machine.succeed("touch /metalminds/paperless/extra2")
              machine.succeed("zfs snapshot metalminds/paperless@later")
              machine.succeed("echo y | restore paperless @zfs-auto-snap_frequent-t >&2")
              state("z1")
              machine.fail("test -e /metalminds/paperless/extra2")
              machine.succeed("zfs list -H metalminds/paperless@later")
              machine.succeed("systemctl is-active paperless-web paperless-consumer paperless-scheduler paperless-task-queue postgresql")
              assert psql("paperless", "select count(*) from pg_indexes where tablename = 't'") == "1"
              machine.fail("zfs list -H -o name | grep restore-scratch")
              machine.succeed("echo y | restore paperless --undo >&2")
              state("z2")
              machine.succeed("test -e /metalminds/paperless/extra2")

          with subtest("restore paperless @zfs-snapshot refuses a cluster snapshot from another instant, and changes nothing"):
              machine.succeed("zfs snapshot metalminds/paperless@apart")
              machine.succeed("zfs snapshot metalminds/postgresql@apart")
              snaps = machine.succeed("zfs list -H -t snapshot -o name")
              out = machine.fail("echo y | restore paperless @apart 2>&1")
              assert "taken at the same instant" in out, out
              out = machine.fail("echo y | restore paperless @missing 2>&1")
              assert "no ZFS snapshot" in out, out
              state("z2")
              assert machine.succeed("zfs list -H -t snapshot -o name") == snaps

          with subtest("the nightly run: every dataset at one instant, each job from it, then maintenance"):
              write("v5")
              machine.execute("harmony-nightly >&2")
              machine.succeed("test -e /run/maintenance-ran")
              tags = set()
              for name in ["paperless", "postgresql", "minecraft-worlds", "documents"]:
                  out = machine.succeed(f"restic-paperless snapshots --json --path /metalminds/{name} | jq -r 'map(.tags[0]) | last'").strip()
                  tags.add(out)
              assert len(tags) == 1 and None not in tags, tags
              assert machine.succeed("restic-paperless dump --path /metalminds/paperless latest /metalminds/paperless/file").strip() == "v5"
              # logseq's hook stops a unit the VM doesn't have, so it fails: no snapshot, no backup, and the
              # run carries on with every other dataset.
              assert machine.succeed("restic-paperless snapshots --json --path /metalminds/logseq | jq length").strip() == "0"
              [tag] = tags
              machine.succeed(f"zfs list -H metalminds/paperless@{tag} metalminds/postgresql@{tag}")
              machine.fail("test -e /run/restic-zfs-snapshot/nightly")

          with subtest("backup --all: starts the nightly unit, waits for it, and leaves no log follower behind"):
              out = machine.succeed("backup --all | tee /dev/stderr")
              # The unit's last line, written as it finished.
              assert out.count("daily-done") == 1, out
              machine.succeed("test -e /run/daily-ran")
              machine.fail("pgrep -f 'journalctl --follow --quiet --unit restic-backups-daily'")

          with subtest("restore-snapshots-prune: a backup snapshot goes once restic has no backup of it, and only then"):
              # Named for 1970, so older than a day: one restic never had, one it has.
              machine.succeed("zfs snapshot metalminds/paperless@restic-1000", "zfs snapshot metalminds/paperless@restic-2000")
              machine.succeed("restic-paperless backup --tag restic-2000 /metalminds/paperless >&2")
              machine.succeed("systemctl start restore-snapshots-prune")
              machine.fail("zfs list -H metalminds/paperless@restic-1000")
              machine.succeed("zfs list -H metalminds/paperless@restic-2000")
              # Too young to judge: still kept though restic doesn't have it.
              young = machine.succeed("echo restic-$(date +%s)").strip()
              machine.succeed(f"zfs snapshot metalminds/paperless@{young}")
              machine.succeed("systemctl start restore-snapshots-prune")
              machine.succeed(f"zfs list -H metalminds/paperless@{young}")
              machine.succeed(f"zfs list -H metalminds/paperless@{tag}")

          with subtest("restore points: listed, filtered, and picked by time - a local snapshot or a download"):
              out = machine.succeed("restore paperless")
              assert "@zfs-auto-snap_frequent-t" in out, out
              assert f"download  {sid1}" in out, out  # its local snapshot was deleted above
              assert f"backup    @{name2}" in out, out
              # No cluster snapshot from the same transaction, so no database: not a point.
              for gone in ["@later", "@apart", "pre-restore"]:
                  assert gone not in out, (gone, out)
              assert " snapshot " not in machine.succeed("restore paperless --backup"), "--backup lists backups only"
              # logseq's backups run a prepare step, so its list leaves out other snapshots unless --any.
              machine.succeed("zfs snapshot metalminds/logseq@zfs-auto-snap_frequent-l")
              assert "zfs-auto-snap_frequent-l" not in machine.succeed("restore logseq")
              assert "zfs-auto-snap_frequent-l" in machine.succeed("restore logseq --any")

              write("t1")
              machine.succeed("zfs snapshot metalminds/paperless@zfs-auto-snap_frequent-t1 metalminds/postgresql@zfs-auto-snap_frequent-t1")
              t1 = int(machine.succeed("zfs get -H -p -o value creation metalminds/paperless@zfs-auto-snap_frequent-t1"))
              machine.succeed("sleep 2")
              write("t2")
              # A time is the newest point at or before it, and may be several words.
              out = machine.succeed(f"echo y | restore paperless $(date -d @{t1 + 1} '+%F %T') 2>&1")
              assert "is the snapshot from" in out, out
              state("t1")
              machine.succeed("echo y | restore paperless --undo >&2")
              state("t2")
              # Just after the first backup, before any later point: its download.
              n1 = int(name1.removeprefix("restic-"))
              out = machine.succeed(f"echo y | restore paperless $(date -d @{n1} '+%F %T') 2>&1")
              assert "is the download from" in out, out
              state("v1")
              machine.succeed("echo y | restore paperless --undo >&2")
              state("t2")
              out = machine.fail("restore paperless 1970-01-01 2>&1")
              assert "no restore point at or before" in out, out
              out = machine.fail("restore paperless notatime 2>&1")
              assert "isn't a time" in out, out

          with subtest("a dataset's user/group: only what needs it is re-owned, so other files keep their ctime"):
              machine.succeed(
                  "mkdir -p /metalminds/paperless/album",
                  "echo a > /metalminds/paperless/album/old.jpg",
                  "chown paperless:paperless /metalminds/paperless/album /metalminds/paperless/album/old.jpg",
                  "chmod 775 /metalminds/paperless/album",
                  "chmod 664 /metalminds/paperless/album/old.jpg",
                  "ensure-paperless",
              )
              ctimes = "find /metalminds/paperless -printf '%C@ %p\\n' | sort"
              before = machine.succeed(ctimes)
              machine.succeed(
                  "sleep 1.1",
                  "echo b > /metalminds/paperless/album/new.jpg",
                  "chmod 644 /metalminds/paperless/album/new.jpg",
                  "mkdir -m 755 /metalminds/paperless/album/new-dir",
                  "touch /metalminds/paperless/album/run.sh",
                  "chmod 744 /metalminds/paperless/album/run.sh",
                  "ensure-paperless",
              )
              # What's new is fixed - `g+rwX`: a folder gets group rwx, a file group rw, and group x
              # only if it had an x bit - and nothing that was already right was touched.
              for name, mode in [("new.jpg", "664"), ("new-dir", "775"), ("run.sh", "774")]:
                  got = machine.succeed(f"stat -c '%U:%G %a' /metalminds/paperless/album/{name}").strip()
                  assert got == f"paperless:paperless {mode}", (name, got)
              after = machine.succeed(ctimes)
              # (The album's own ctime moves with the new file in it.)
              unchanged = [line for line in before.splitlines() if not line.endswith("/album")]
              for line in unchanged:
                  assert line in after, (line, after)

          with subtest("a dataset without groupWritable: only re-owned, its group gains no write"):
              machine.succeed(
                  "mkdir -m 755 /metalminds/home-assistant/dir",
                  "echo a > /metalminds/home-assistant/dir/secrets.yaml",
                  "chmod 644 /metalminds/home-assistant/dir/secrets.yaml",
                  "ensure-home-assistant",
              )
              # An app's own state stays as private as the app made it: the owner is fixed, the modes
              # aren't opened to the group.
              for name, mode in [("dir", "755"), ("dir/secrets.yaml", "644")]:
                  got = machine.succeed(f"stat -c '%U:%G %a' /metalminds/home-assistant/{name}").strip()
                  assert got == f"hass:hass {mode}", (name, got)

          with subtest("cache folders stay on the root disk, out of the dataset"):
              pms = "'/var/lib/plex/Plex Media Server'"
              ds = "'/metalminds/plex/Plex Media Server'"
              cache = "'/var/cache/zfs-datasets/metalminds/plex/Plex Media Server'"
              machine.succeed(
                  f"mkdir -p {pms}/Media/x {pms}/Cache",
                  f"echo db > {pms}/library.db",
                  f"echo preview > {pms}/Media/x/p.bif",
                  "chown -R plex:plex /var/lib/plex",
                  "ensure-plex",
              )
              # Moved out of the old folder before the copy (a rename: same disk), so neither the
              # dataset nor its snapshots ever held it; the dataset has only the empty mount points.
              assert machine.succeed(f"cat {cache}/Media/x/p.bif").strip() == "preview"
              assert machine.succeed(f"stat -c %U {cache}/Media/x/p.bif").strip() == "plex"
              assert machine.succeed(f"cat {ds}/library.db").strip() == "db"
              machine.succeed(f"[ -d {ds}/Media ] && [ -z \"$(ls -A {ds}/Media)\" ]")
              machine.succeed(f"[ -d {cache}/Cache ] && [ -z \"$(ls -A {ds}/Cache)\" ]")
              # Runs again without changing anything.
              machine.succeed("ensure-plex")
              assert machine.succeed(f"cat {cache}/Media/x/p.bif").strip() == "preview"

              # Something left in the dataset's mount point (a restored old snapshot, say) moves too:
              # across filesystems this time, so a copy, then the original goes.
              machine.succeed(f"echo t > {ds}/Cache/t", "ensure-plex")
              assert machine.succeed(f"cat {cache}/Cache/t").strip() == "t"
              machine.succeed(f"[ -d {ds}/Cache ] && [ -z \"$(ls -A {ds}/Cache)\" ]")
              # Never over a cache folder that already holds data (restoring a point from before the
              # folder became a cache): the dataset's copy goes, the one the app has been using stays.
              machine.succeed(f"echo u > {ds}/Cache/u", "ensure-plex")
              machine.succeed(f"[ -d {ds}/Cache ] && [ -z \"$(ls -A {ds}/Cache)\" ]")
              assert machine.succeed(f"cat {cache}/Cache/t").strip() == "t"
              machine.fail(f"test -e {cache}/Cache/u")
        '';
      };
    };
}

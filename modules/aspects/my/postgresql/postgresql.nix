{ lib, ... }:
let
  # Was the NixOS default (`/var/lib/postgresql/<major>`) on harmony's root disk until the
  # `postgresql` dataset below; the guard in `preStart` still checks it.
  legacyDir = "/var/lib/postgresql";
in
{
  # The host's own `services.postgresql` - shared by every service that keeps its database there
  # (Authentik, autobrr, Dawarich, Home Assistant, Immich, Mealie, Nextcloud, Paperless,
  # rreading-glasses, RomM, Tandoor) - pinned to an explicit major `version` rather than whatever
  # `system.stateVersion` picks, so a major upgrade is a visible change here. Bumping it needs the
  # data pg_upgraded into the new major's directory first (see the NixOS manual's "Upgrading"
  # section of the PostgreSQL chapter - 16 -> 19 was done with a script based on it, in this
  # file's git history); the `preStart` guard below refuses to start rather than silently initdb
  # an empty cluster (that every service would then recreate its database in) if that step was
  # skipped.
  my.postgresql = { version }: {
    # The cluster lives on ZFS, so it gets the same automatic snapshots as every other dataset
    # (atomic, so crash-consistent for Postgres). No `user`/`group`: their recursive `chmod g+rwX`
    # would make Postgres refuse its data directory (0700/0750 only), and `migrateFrom`'s `cp -a`
    # already keeps postgres's own ownership and modes.
    dataset = {
      # Snapshotted datasets are all backed up offsite (backup.nix), but restic copying the live
      # cluster files could catch a database mid-write, so they're excluded - the same as
      # backup.nix's `sqlite` does for live SQLite files. Each service's own dataset already gets a
      # `pg_dump` of its database (`postgres = "<database>"`), and Nix recreates the roles
      # (`ensureUsers`). Empty `restoreUnits`: `restore-postgresql` has nothing of the cluster to put
      # back, so it mustn't stop Postgres (and every app on it) to do it.
      backup = {
        exclude = [ "/metalminds/postgresql/[0-9]*" ];
        restoreUnits = [ ];
      };

      migrateFrom = legacyDir;
      name = "postgresql";
      pool = "metalminds";

      properties = {
        # Postgres writes 8K pages, and ZFS rewrites a whole record to change any part of it, so the
        # default 128K would turn every page write into a 128K one - wear and latency on the SSDs
        # below for nothing. 16K is the usual choice for Postgres on ZFS (compresses better than 8K,
        # and neighbouring pages are often written together).
        recordsize = "16K";
        # Keeps every block on the pool's mirrored SSD special vdev, not the raidz2 hard drives.
        # The pool's own 64K would already cover 16K records; set here so it doesn't depend on that.
        special_small_blocks = "16K";
      };

      units = [ "postgresql" ];
    };

    nixos =
      { config, pkgs, ... }:
      let
        cfg = config.services.postgresql;
      in
      {
        services.postgresql = {
          package = pkgs."postgresql_${version}";
          dataDir = "/metalminds/postgresql/${cfg.package.psqlSchema}";
        };

        # NixOS's own preStart initdb's a fresh cluster whenever the configured major's data
        # directory is empty. Right after a `version` bump whose data wasn't pg_upgraded first, or
        # if the data was never copied out of `legacyDir`, that would be an EMPTY cluster every
        # service then recreates its database in, while the real data sits elsewhere - so refuse
        # instead.
        systemd.services.postgresql.preStart = lib.mkBefore ''
          if ! test -e ${cfg.dataDir}/PG_VERSION \
            && { compgen -G '${dirOf cfg.dataDir}/*/PG_VERSION' || compgen -G '${legacyDir}/*/PG_VERSION'; } > /dev/null; then
            echo "Refusing to initdb ${cfg.dataDir}: a cluster exists in ${dirOf cfg.dataDir} or ${legacyDir} - pg_upgrade or copy it first (see modules/aspects/my/postgresql)." >&2
            exit 1
          fi
        '';
      };
  };
}

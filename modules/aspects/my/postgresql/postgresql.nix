{ lib, ... }: {
  # The host's own `services.postgresql` - shared by every service that keeps its database there
  # (Authentik, autobrr, Home Assistant, Immich, Nextcloud, Paperless, rreading-glasses, RomM) - pinned to an explicit major
  # `version` rather than whatever `system.stateVersion` picks, so a major upgrade is a visible
  # change here. Bumping it needs the data pg_upgraded into the new major's directory first (see
  # the NixOS manual's "Upgrading" section of the PostgreSQL chapter - 16 -> 19 was done with a
  # script based on it, in this file's git history); the `preStart` guard below refuses to start
  # rather than silently initdb an empty cluster (that every service would then recreate its
  # database in) if that step was skipped.
  my.postgresql = { version }: {
    nixos =
      { config, pkgs, ... }:
      let
        cfg = config.services.postgresql;
      in
      {
        services.postgresql.package = pkgs."postgresql_${version}";

        # NixOS's own preStart initdb's a fresh cluster whenever the configured major's data
        # directory is empty. Right after a `version` bump whose data wasn't pg_upgraded first,
        # that would be an EMPTY cluster every service then recreates its database in, while
        # the real data sits in the old major's directory - so refuse instead.
        systemd.services.postgresql.preStart = lib.mkBefore ''
          if ! test -e ${cfg.dataDir}/PG_VERSION && compgen -G '${dirOf cfg.dataDir}/*/PG_VERSION' > /dev/null; then
            echo "Refusing to initdb ${cfg.dataDir}: an older cluster exists in ${dirOf cfg.dataDir} - pg_upgrade it first (see modules/aspects/my/postgresql)." >&2
            exit 1
          fi
        '';
      };
  };
}

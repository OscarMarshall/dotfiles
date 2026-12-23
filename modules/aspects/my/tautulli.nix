let
  port = 8181;
in
{
  my.tautulli =
    {
      global ? false,
    }:
    { host, ... }: {
      # Tautulli's history (its SQLite database), settings and backups, so they get ZFS snapshots
      # and the offsite backup. Its config.ini holds absolute paths under /var/lib/plexpy (logs,
      # backups, cache, ...), so Tautulli keeps seeing that path: the dataset is bind-mounted there
      # inside its service (`bindTo`), filled once from the old directory by `migrateFrom`.
      dataset = {
        bindTo = "/var/lib/plexpy";
        group = "nogroup";
        migrateFrom = "/var/lib/plexpy";
        name = "tautulli";
        pool = "metalminds";
        units = [ "tautulli" ];
        user = "plexpy";
      };

      nixos.services.tautulli = {
        inherit port;
        enable = true;
      };

      virtual-host = {
        inherit global port;
        group = "Infra";
        homepage.description = "Plex monitoring & stats";
        host = host.name;
        icon = "tautulli.svg";
        label = "Tautulli";
        name = "tautulli";
        protected = true;
      };
    };
}

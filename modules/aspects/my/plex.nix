{ den, ... }: {
  my.plex =
    {
      global ? false,
    }:
    { host, ... }: {
      includes = [ (den.batteries.unfree [ "plexmediaserver" ]) ];

      # Plex's database (watch history), metadata and settings, so they get ZFS snapshots and the
      # offsite backup. Plex's own paths stay /var/lib/plex: the dataset is bind-mounted there inside
      # its service (`bindTo`), filled once from the old directory by `migrateFrom`. `Media/` (64 GB
      # of video preview thumbnails) and `Cache/` are regenerable, so they stay on the root disk.
      dataset = {
        bindTo = "/var/lib/plex";

        cache = [
          "Plex Media Server/Cache"
          "Plex Media Server/Media"
        ];

        group = "plex";
        migrateFrom = "/var/lib/plex";
        name = "plex";
        pool = "metalminds";
        units = [ "plex" ];
        user = "plex";
      };

      nixos = { lib, ... }: {
        services.plex = {
          enable = true;
          openFirewall = true;
        };

        # systemd deletes a service's PID file when it stops, from its own view of the filesystem,
        # where /var/lib/plex is the old folder, not the dataset (`bindTo`). Point it at the
        # dataset's real path, or Plex's stale PID file would survive a crash or power cut.
        systemd.services.plex.serviceConfig.PIDFile = lib.mkForce "/metalminds/plex/Plex Media Server/plexmediaserver.pid";
      };

      port-forward = {
        name = "plex";
        port = 32400;
      };

      virtual-host = {
        inherit global;
        group = "Media";
        homepage.description = "Media server";
        host = host.name;
        icon = "plex.svg";
        label = "Plex";
        name = "plex";
        port = 32400;
      };
    };
}

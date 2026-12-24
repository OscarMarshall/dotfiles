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

      nixos.services.plex = {
        enable = true;
        openFirewall = true;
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

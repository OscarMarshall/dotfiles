{
  my.samba = {
    # Samba's `private dir`: `passdb.tdb` (every Samba user's password) and `secrets.tdb` (the
    # server's identity), so they get ZFS snapshots and the offsite backup. Filled once from the old
    # directory by `migrateFrom`. Samba runs as root, so no `user`/`group`.
    dataset = {
      migrateFrom = "/var/lib/samba/private";
      name = "samba";
      pool = "metalminds";

      units = [
        "samba-nmbd"
        "samba-smbd"
        "samba-winbindd"
      ];
    };

    nixos =
      { lib, dataset, ... }:
      let
        shares = builtins.filter (d: d.samba or false) dataset;
      in
      {
        services = {
          samba = {
            enable = true;
            openFirewall = true;

            settings = {
              global = {
                "map to guest" = "Bad User";
                "private dir" = "/metalminds/samba";
              };
            }
            // (lib.listToAttrs (
              map (
                d:
                lib.nameValuePair d.name {
                  browsable = "yes";
                  "guest ok" = if d.guestAccess or false then "yes" else "no";
                  path = "/${d.pool}/${d.name}";
                  "read only" = "yes";
                  "write list" = "@users";
                }
              ) shares
            ));
          };

          samba-wsdd = {
            enable = true;
            openFirewall = true;
          };
        };
      };
  };
}

# Every den host gets a same-named SSH alias for free, but only for whoever has an account there
# under the same den aspect as whoever's applying this config - i.e. the same person, matched by
# aspect identity rather than by username, since the username on each side can differ. `ssh harmony`
# then connects to that host's tailnet (MagicDNS) name, `harmony.ts.<domain>` (my.headscale's
# `base_domain`; every host joins it via my.tailscale), and logs in as whatever that matching
# account is actually named. The tailnet name works on the LAN and away from it alike (Tailscale
# goes direct over the LAN when both ends are there), unlike a LAN IP, which only works at home.
# The full name, not the bare host name, so it doesn't depend on `--accept-dns`'s search domain.
{ config, lib, ... }:
let
  hosts = lib.pipe config.den.hosts [
    builtins.attrValues
    (map builtins.attrValues)
    lib.flatten
  ];
in
{
  my.ssh-client =
    {
      home ? null,
      user ? null,
      ...
    }:
    let
      aliases = lib.concatMap (
        host:
        let
          matchingUser = lib.findFirst (u: u.aspect == aspect) null (builtins.attrValues host.users);
        in
        lib.optional (matchingUser != null) {
          inherit (host) name;

          value = {
            HostName = "${host.name}.ts.${host.domain}";
            User = matchingUser.userName;
          };
        }
      ) hosts;
      aspect = user.aspect or home.aspect or null;
    in
    {
      homeManager.programs.ssh = {
        enable = true;
        enableDefaultConfig = false;

        settings = lib.listToAttrs aliases // {
          "*" = {
            AddKeysToAgent = "no";
            Compression = false;
            ControlMaster = "no";
            ControlPath = "~/.ssh/master-%r@%n:%p";
            ControlPersist = "no";
            ForwardAgent = false;
            HashKnownHosts = false;
            ServerAliveCountMax = 3;
            ServerAliveInterval = 0;
            UserKnownHostsFile = "~/.ssh/known_hosts";
          };
        };
      };

      # known_hosts, plus id_ed25519 - the home-manager age key (see modules/aspects/users/oscar). Only
      # with a host `user` (a standalone home has no my.preservation). `preserve`
      # (modules/aspects/my/preserve.nix) is inert without my.preservation.
      preserve = lib.optionalAttrs (user != null) {
        users.${user.userName}.directories = [
          {
            directory = ".ssh";
            mode = "0700";
          }
        ];
      };
    };
}

# The `listen-port` attribute: a port a service listens on that no `virtual-host` or `port-forward`
# record already names - an internal API, a metrics endpoint, a port a service picks by default.
# Any aspect contributes one (or a list), and `my.listen-port` fails evaluation when two different
# names claim the same port, so two services can't both bind it and leave whichever starts second
# crash-looping (Authentik and OpenCloud on 9300, 2026-12-28 - see opencloud.nix).
#
#   name     - (required) the service; entries with the same name may repeat a port (a service
#              declaring its port both here and as a `virtual-host`, say).
#   port     - (required) the port.
#   protocol - (optional, default "tcp") "tcp" or "udp".
#
# The check also reads every `virtual-host` record nginx proxies to on this machine's loopback (its
# `host`, and no `upstreamHost` such as a VPN namespace's address, which has ports of its own) and
# every `port-forward` (the same port, listened on here). It only knows declared ports: declare the
# implicit ones too, as authentik.nix and opencloud.nix do.
{ lib, ... }: {
  den.attributes.listen-port = {
    description = "Ports services on the host listen on, checked for collisions";

    type = lib.types.submodule {
      options = {
        name = lib.mkOption { type = lib.types.str; };
        port = lib.mkOption { type = lib.types.port; };

        protocol = lib.mkOption {
          default = "tcp";

          type = lib.types.enum [
            "tcp"
            "udp"
          ];
        };
      };
    };
  };

  my.listen-port.nixos =
    {
      lib,
      host,
      listen-port,
      port-forward,
      virtual-host,
      ...
    }:
    let
      claims =
        map (p: { inherit (p) name port protocol; }) (listen-port ++ port-forward)
        ++ map (vh: {
          inherit (vh) name port;
          protocol = "tcp";
        }) (lib.filter (vh: vh ? port && vh.host == host.name && !(vh ? upstreamHost)) virtual-host);

      clashes = lib.filterAttrs (_: names: lib.length names > 1) (
        lib.mapAttrs (_: cs: lib.unique (map (c: c.name) cs)) (lib.groupBy (c: "${c.protocol}/${toString c.port}") claims)
      );
    in
    {
      assertions = lib.mapAttrsToList (port: names: {
        assertion = false;
        message = "Port ${port} is claimed by ${lib.concatStringsSep ", " names} (listen-port.nix): whichever starts second can't bind it.";
      }) clashes;
    };
}

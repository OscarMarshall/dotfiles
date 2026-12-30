# Client side of my.headscale: joins this host to the self-hosted tailnet, so it's reachable from
# anywhere (no port-forward, unlike a plain WireGuard peer would need) with no manual "turn the VPN
# on" step.
#
# Joining is a one-time, human step per install, through Authentik (headscale.nix's `oidc`):
#   sudo tailscale up --login-server=https://headscale.harmony.silverlight.nexus --accept-dns
# prints a URL; signing in there registers the node to that Authentik user. tailscaled then
# persists its login in /var/lib/tailscale and reconnects on its own every boot.
#
# harmony doesn't need that: it hosts headscale, so headscale.nix's headscale-self-join mints a
# throwaway key and joins it automatically, as its own `harmony` user.
#
# Direct connections: tailscaled listens on one fixed UDP port (`port` below), opened in the firewall
# and, on a host behind the Meraki MX (harmony - meraki.nix only applies the rule there), forwarded
# to it. Without that, two peers both behind hard NAT (e.g. a laptop on a network whose NAT maps
# each destination to a different port - `tailscale netcheck`'s `MappingVariesByDestIP: true`)
# can't hole-punch to each other and every packet goes through a DERP relay instead.
# `tailscale ping <host>` says which path it took.
let
  port = 41641;
in
{
  my.tailscale = {
    nixos.services.tailscale = {
      inherit port;
      enable = true;
      openFirewall = true;
    };

    port-forward = {
      inherit port;
      name = "tailscale";
      protocol = "udp";
    };

    # The node's identity (machine/node keys) and login live here. Without it an ephemeral-root
    # host (tensoon) would drop out of the tailnet on every boot and need logging in again, coming
    # back as a brand-new node with a fresh tailnet IP and leaving a stale entry in
    # `headscale nodes list`. Inert on hosts without my.preservation (see preserve.nix).
    preserve.directories = [ "/var/lib/tailscale" ];
  };
}

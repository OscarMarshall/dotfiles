let
  harmony-root = "harmony.silverlight.nexus";
in
{
  den = {
    hosts.x86_64-linux = {
      harmony = {
        # Cloudflare zone ID for silverlight.nexus (zone's Overview page in the dashboard) - not
        # a secret, just an account-specific resource identifier, so it lives here as ordinary
        # version-controlled Nix rather than a `TF_VAR_cloudflare_zone_id` to set by hand.
        cloudflare-zone-id = "fd6114da0198bfb78fa93059a879f5fb";

        # DNS-as-code (modules/aspects/my/dns.nix) reads this for every DNS record this host
        # produces - its `*.harmony.silverlight.nexus` wildcard and every canonicalized service's
        # global alias alike. A CNAME to `dynamic-ipv4-record` below rather than a static IP, so
        # there's no TF_VAR_harmony_ipv4 to keep up to date by hand.
        dns-record = {
          content = harmony-root;
          type = "CNAME";
        };

        # An A record (IPv4 only, no AAAA) that harmony keeps pointed at its own public IPv4 with
        # the `dynamic-ipv4-record` service (modules/aspects/my/dns.nix); Terraform doesn't manage
        # it. It replaces a
        # CNAME to the Meraki's dynamic-DNS name (home-dcgmhnhtnd.dynamic-m.com), which also
        # resolves to the Meraki's OWN IPv6 address - and port forwarding is IPv4-only, so HTTPS
        # there timed out. Browsers fell back to IPv4; clients that don't (the Dawarich Android app)
        # just failed. It's the host's own root name, so it also serves homepage.nix's landing page,
        # and Terraform skips its usual root CNAME (dns.nix). The `*.harmony` wildcard never matches
        # its own base name, so the record going missing can't make the wildcard a CNAME loop.
        dynamic-ipv4-record = harmony-root;
        # Router-as-code (modules/aspects/my/meraki.nix) reads this to target every inbound
        # port-forwarding rule this host requests (via the `port-forward` attribute) at harmony itself
        # on the Meraki MX's LAN. A static/DHCP-reserved address on the Meraki network.
        lan-ip = "10.10.10.16";

        # The domain harmony lived at before silverlight.nexus. Its DNS records stay in its old
        # Cloudflare zone (dns.nix, minecraft-servers.nix), and nginx.nix serves a redirect vhost for
        # every old hostname, pointing at its new one. Drop this whole attribute to retire it.
        #
        # It's set NOT to auto-renew, so it has to be retired before it lapses - dns.nix starts
        # emitting a build warning with the steps once the flake's last commit is on or after
        # `warn-from` (a Unix timestamp, since pure evaluation has no clock to compare a date with).
        legacy-domain = {
          cloudflare-zone-id = "a4f841b1f4d00f1e36e129bae37f70d3";
          name = "silverlight-nex.us";
          warn-from = 1816300800; # 2027-07-23T00:00:00Z
        };

        # Meraki network ID for harmony's network ("Scadrial" - Network-wide > Settings, or the
        # Dashboard API). Same reasoning as `cloudflare-zone-id` above - not a secret.
        meraki-network-id = "L_585467951558176291";
      };

      melaan.graphical = true;
      tensoon.graphical = true;
    };

    # Each user is declared once and names the hosts they have an account on; Den lists them on
    # those hosts. Per-host settings for a user still go in `den.hosts.<system>.<host>.users.<name>`.
    users = {
      adelline.hosts = [ "melaan" ];

      oscar.hosts = [
        "harmony"
        "melaan"
        "tensoon"
      ];
    };
  };
}

# Router-as-code for harmony's Meraki MX, managed via terranix (Nix -> Terraform config, see
# modules/terranix.nix) and the Meraki Terraform provider.
#
#   nix run .#harmony-tf.plan   — preview changes
#   nix run .#harmony-tf        — apply
#   nix run .#harmony-tf.destroy
#   nix develop .#harmony-tf    — shell with opentofu
#   nix build .#harmony-tf.config — inspect the generated config.tf.json
#
# The Meraki Dashboard API key is never written into the generated config or into Terraform state -
# the provider reads it from the MERAKI_API_KEY env var, contributed below via
# `settings.terraform = true;` (modules/terranix.nix). Run `agenix edit secrets/meraki-api-key.age`
# once to create it, then `agenix rekey -a` to materialize it (from any machine with the YubiKey,
# same as any other secret).
#
# The `nix run .#harmony-tf*` commands above, by contrast, only work when run ON harmony itself
# (never off-host, e.g. a dev laptop) - they read the already-decrypted
# `/run/agenix/meraki-api-key` rather than the raw secret file, and harmony's own ZFS dataset
# backs Terraform state too (see modules/terranix.nix's own comments on both).
# `harmony-tf-apply.service` also runs `plan`/`apply` automatically on every `nixos-rebuild
# switch` that changes anything Terraform-relevant, so applying by hand is normally unnecessary.
#
# One-time setup on Meraki's side: generate a Dashboard API key (Organization > Settings > Dashboard
# API access), and find harmony's network ID (Network-wide > Settings, or via the Dashboard API),
# set as `host.meraki-network-id` (see modules/den.nix; not a secret, just an account-specific
# identifier, so it's ordinary version-controlled Nix rather than a TF_VAR to set by hand).
#
# UNLIKE Cloudflare's `cloudflare_dns_record` (one resource per record - see dns.nix),
# `meraki_appliance_port_forwarding_rules` represents a network's ENTIRE
# port-forwarding rule list in a single resource/API call - the same "replaces everything" shape as
# Namecheap's `setHosts`, which DNS deliberately avoids. Every rule the router should keep MUST be
# requested via the `port-forward` attribute (modules/aspects/my/port-forward.nix) - anything not
# declared there is removed on the next apply.
#
# `uplink` is hardcoded to "both" (every WAN interface) below - correct for a single-WAN setup;
# revisit if harmony's MX ever gets a second WAN uplink that some rules should exclude.
{
  my.meraki = { host, ... }: {
    secrets.meraki-api-key = {
      rekeyFile = ../../../secrets/meraki-api-key.age;
      settings.terraform = true;
    };

    terranix =
      { lib, port-forward, ... }:
      lib.optionalAttrs (host ? lan-ip) {
        # Migration off the deprecated cisco-open/meraki provider, whose
        # `meraki_networks_appliance_firewall_port_forwarding_rules` managed this same rule list:
        # `import` adopts the live rule list under the new type, so nothing is deleted and recreated.
        # The old resource can't be dropped with a `removed` block - even a forget makes OpenTofu
        # install, configure (with its old MERAKI_DASHBOARD_API_KEY) and refresh cisco-open/meraki.
        # So BEFORE switching harmony to this config, drop it by hand while the old provider still
        # works (on harmony, from main): `sudo nix run .#harmony-tf.init` then `sudo nix run
        # .#harmony-tf.terraform -- state rm
        # meraki_networks_appliance_firewall_port_forwarding_rules.harmony`. Otherwise
        # harmony-tf-apply fails at `tofu init` (router untouched). Delete this `import` once
        # harmony-tf-apply has run.
        import = [
          {
            id = host.meraki-network-id;
            to = "meraki_appliance_port_forwarding_rules.${host.name}";
          }
        ];

        # Credentials aren't set here - the provider reads api_key from MERAKI_API_KEY, so nothing
        # sensitive lands in this config or in Terraform state.
        provider.meraki = { };

        resource.meraki_appliance_port_forwarding_rules.${host.name} = {
          network_id = host.meraki-network-id;

          rules = map (pf: {
            inherit (pf) name;
            allowed_ips = [ "any" ];
            lan_ip = host.lan-ip;
            local_port = toString pf.port;
            protocol = pf.protocol or "tcp";
            public_port = toString pf.port;
            uplink = "both";
          }) port-forward;
        };

        # CiscoDevNet/meraki is Cisco's maintained provider (cisco-open/meraki is deprecated in its
        # favour) and publishes stable releases, so unlike its predecessor it needs no exact
        # prerelease pin.
        terraform.required_providers.meraki.source = "CiscoDevNet/meraki";
      };
  };
}

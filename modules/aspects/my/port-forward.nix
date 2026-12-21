# The `port-forward` attribute: any aspect contributes one (or a list) alongside its `nixos` config to
# request an inbound port-forwarding rule on the host's Meraki MX (modules/aspects/my/meraki.nix).
# Lives in its own file for the same reason virtual-host.nix does - it no longer belongs to any
# single consumer.
#
# Record shape (a plain attrset, or list of attrsets, under `port-forward = ...;` - never a
# function; see modules/terranix.nix for why that matters for any aspect consuming it as a class
# field). Den auto-flattens list-valued attribute contributions, so an aspect requesting more than one
# port (e.g. a service with multiple worlds) just returns a list.
#
#   name                 - (required) short identifier, used as the Meraki rule's `name`.
#   port                 - (required) the port to forward - same on both the public (WAN) and local
#                          (LAN) side, matching every rule currently configured on harmony's router.
#   protocol             - (optional, default "tcp") "tcp" or "udp".
#
# Typed (den.attributes.<name>.type): a misspelt or wrongly-typed field fails in the aspect that
# emitted it, and `protocol` arrives already defaulted.
{ lib, ... }: {
  den.attributes.port-forward = {
    description = "Inbound port-forwarding rules requested on the host's Meraki MX, applied via Terraform";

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
}

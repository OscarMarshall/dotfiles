# The `virtual-host` attribute: any service aspect contributes one alongside its `nixos` config to get
# a reverse-proxied vhost (nginx.nix), a Homepage dashboard tile (homepage.nix), a Cloudflare DNS
# record (dns.nix), and/or a native OIDC application in Authentik (authentik.nix) - declared once,
# consumed by all four. Lives in its own file since it no longer belongs to any single consumer.
#
# Record shape (every producer is a plain attrset under `virtual-host = {...};`, never a function -
# see modules/terranix.nix for why that matters for any aspect consuming it as a class field):
#
#   name                - (required) short service identifier. The reverse-proxied hostname is
#                         derived as `${name}.${host.name}.<domain>` unless `url` overrides it
#                         (homepage.nix's own root-domain vhost is the one legitimate exception).
#   host                - (required) `host.name` of the contributing entity. Stamped on every
#                         record so a future multi-host setup can filter/aggregate correctly;
#                         nginx.nix doesn't currently filter on it (attributes are already scoped
#                         per-entity by den), but it's there so that mechanism keeps working if
#                         that scoping assumption ever needs a defensive check again.
#   port                - (optional) upstream port nginx proxy_passes to. Omit for backends that
#                         aren't a plain HTTP proxy_pass target (e.g. Nextcloud's PHP-FPM,
#                         Authentik's own nginx integration, which supply their own `locations`).
#   upstreamHost        - (optional) upstream host nginx proxy_passes to, defaults to 127.0.0.1.
#                         For backends confined to a non-default network namespace (e.g.
#                         VPN-Confinement), where the upstream isn't reachable on loopback.
#   websockets          - (optional, bool) proxy WebSocket upgrades.
#   protected           - (optional, bool) gate behind Authentik forward-auth, on the auto-generated
#                         `locations."/"` nginx.nix builds. That location exists for a `port`-less
#                         vhost too (no proxyPass, e.g. one serving a static `root`), but not for
#                         any `locations` the service supplies itself.
#   bypassAuthPaths     - (optional, list of regex str) path regexes (e.g. `"^/api"`) nginx.nix
#                         proxies to `port` in their own locations, skipping the `protected`
#                         forward-auth gate - for endpoints called machine-to-machine with an API
#                         key. Authentik's identity headers are blanked there, so a client can't
#                         supply its own.
#   open                - (optional, bool) grant the Authentik application to every `user`-group
#                         member, not just `admin`, without filing it under an open group (Media,
#                         Personal) that otherwise implies that - e.g. the docs site, an Infra-group
#                         page every account holder should still be able to read.
#   basicAuthSecret     - (optional) names an age secret holding an htpasswd-format (APR1-MD5)
#                         credentials file - gates the vhost on HTTP Basic Auth instead of
#                         Authentik, for backends called by scripts/machines rather than browsers
#                         (no session to carry a forward-auth cookie). Mutually exclusive with
#                         `protected` in practice, like `oidc` above. Only takes effect when `port`
#                         is set.
#   preserveCookieFlags - (optional, bool) skip nginx's blanket cookie-security rewrite, for
#                         backends that set their own correct Set-Cookie flags.
#   proxyTimeout        - (optional, int seconds) override nginx's default 60s
#                         proxy_{connect,send,read}_timeout trio (from recommendedProxySettings)
#                         for a backend whose own request handling can legitimately take longer -
#                         e.g. one that calls out to a slow external API synchronously. Only takes
#                         effect when `port` is set.
#   maxBodySize         - (optional, nginx size string e.g. "50000M") override nginx's 10m default
#                         client_max_body_size for this vhost, for backends that accept large
#                         uploads (photos/videos). Applies to every location, `port` or not.
#   global              - (optional, bool) also serve at the bare `<name>.<domain>` alias (an
#                         nginx `serverAlias`) and generate a `cloudflare_dns_record` for it.
#   url                 - (optional) explicit override for the derived hostname.
#   label               - (optional) human-readable display name, defaulting to `name`. Used for
#                         BOTH the Homepage tile's title and the Authentik application's name, so
#                         a service is called the same thing everywhere it's presented to a person.
#                         Only needed where `name` (a lowercase URL component) isn't the brand's own
#                         styling - e.g. `name = "qbittorrent"` but `label = "qBittorrent"`.
#   icon                - (optional) service icon, used for BOTH the Homepage tile and the Authentik
#                         application (see `label`). Either a Homepage icon reference - a
#                         dashboard-icons filename (`"sonarr.svg"`) or `"mdi-<name>"`, see
#                         https://gethomepage.dev/configs/services/#icons - or an absolute URL, for
#                         apps whose only real logo lives in their own upstream repo - or a Nix
#                         path to a local SVG (`./icons/<name>.svg`), served from Authentik's
#                         vhost, for an icon nothing upstream offers in usable form: e.g. a
#                         single-colour logo recoloured with a `prefers-color-scheme` media query
#                         so it stays visible on both light and dark themes. Prefer SVG,
#                         but only a square one without fixed `width`/`height` attributes:
#                         Authentik's library renders an SVG at its intrinsic size (so a
#                         `width="24"` one comes out tiny) and stretches a wide one edge to edge.
#                         Use the `.png` variant (or a square variant of the logo) otherwise.
#                         authentik.nix translates the shorthands into plain URLs for `meta_icon`.
#   group               - (optional) which section this service is filed under, for BOTH the Homepage
#                         dashboard and Authentik's application library (see `label`). Required in
#                         practice for anything with a `homepage` block below, since a tile has to
#                         land in some section.
#   homepage            - (optional) `{ description; widget ? {...}; }` - contributes a Homepage
#                         dashboard tile (`label`/`icon`/`group` above feed it too, but live at the
#                         top level since Authentik wants the same three). Omit for a service that
#                         shouldn't appear on the dashboard at all but may still be an Authentik
#                         application (e.g. qbittorrent). `widget.api-key` (optional, bool) marks the
#                         widget as needing an API key - homepage.nix finds the matching secret by
#                         scanning for `settings.homepage = "<this name>";` on that same aspect's
#                         `secrets` field (modules/aspects/my/homepage.nix), rather than this record
#                         naming the secret directly.
#   hidden              - (optional, bool) keep the service's Authentik application (and its policy
#                         bindings) but leave it out of Authentik's application library, via
#                         Authentik's own `blank://blank` launch-URL convention - for a service whose
#                         only browser-facing pages are its login flow (e.g. headscale), so there's
#                         nothing to launch. Homepage needs no equivalent: omit `homepage` instead.
#   oidc                - (optional) `{ redirect-paths; client-secret; public?; sub-mode?; launch-path?; email-verified?; }` - requests a native
#                         OAuth2/OIDC Provider + Application from Authentik, for a service that
#                         handles its own OIDC login rather than sitting behind Authentik's
#                         forward-auth (`protected` above - a different mechanism, mutually
#                         exclusive with this one in practice). `redirect-paths` is a list of
#                         PATH-ONLY callback routes (e.g. `[ "/login" ]`, whatever the service's own
#                         OIDC docs say to register) - authentik.nix registers one full redirect URI
#                         per path, per hostname this record is actually reachable at (its derived/
#                         overridden `url`, plus the canonical `<name>.<domain>` too if `global`) -
#                         so a globally-exposed service doesn't break OIDC login for people using
#                         the canonical URL. `client-secret` names an age secret (declared on that
#                         same aspect's `secrets` field, with `settings.terraform = "variable";` -
#                         see modules/terranix.nix's header comment) holding the OIDC client secret
#                         value the service itself was already configured to send. Optional
#                         `sub-mode` sets the provider's `sub_mode` (Authentik's own default is
#                         `hashed_user_id`) - e.g. `"user_username"` for a service that has to name
#                         its administrator by `sub` claim in its own config (prusa-connect.nix).
#                         Optional `launch-path` is a path that the Authentik application's tile
#                         opens instead of the bare site - e.g. a route that starts the service's
#                         own OIDC login, so the tile signs you straight in. The tile opens the
#                         canonical `<name>.<domain>` for a `global` host, else the service's `url`.
#                         Optional `email-verified = true;` swaps Authentik's stock `email` scope
#                         mapping (which always claims `email_verified: false`) for one claiming
#                         `true` - for a service that ignores an unverified email outright and
#                         matches accounts on it (beszel.nix), or refuses such a login outright
#                         (romm.nix). Only for services whose accounts are already keyed on the
#                         Authentik email anyway.
#                         Optional `public = true;` makes it a PUBLIC client (no secret; the
#                         service's own browser/desktop/mobile apps use the code flow with PKCE),
#                         for a service whose clients all talk to Authentik directly rather than
#                         through its server (opencloud.nix). Leave out `client-secret` then. It
#                         also attaches the `offline_access` scope mapping, since such clients keep
#                         themselves signed in with refresh tokens, not a server-side session.
#
# Typed with `attributeRecord` (modules/attribute-record.nix): the boolean flags default to `false`,
# as every reader already assumed, and the remaining fields stay absent when unset, since readers
# test for them with `?`.
{ lib, attributeRecord, ... }: {
  den.attributes.virtual-host = {
    description = "Reverse-proxied virtual hosts served by nginx, optionally exposed globally and/or on the Homepage dashboard";

    type = attributeRecord {
      options = {
        bypassAuthPaths = lib.mkOption {
          default = [ ];
          type = lib.types.listOf lib.types.str;
        };

        global = lib.mkOption {
          default = false;
          type = lib.types.bool;
        };

        hidden = lib.mkOption {
          default = false;
          type = lib.types.bool;
        };

        host = lib.mkOption { type = lib.types.str; };
        name = lib.mkOption { type = lib.types.str; };

        open = lib.mkOption {
          default = false;
          type = lib.types.bool;
        };

        preserveCookieFlags = lib.mkOption {
          default = false;
          type = lib.types.bool;
        };

        protected = lib.mkOption {
          default = false;
          type = lib.types.bool;
        };

        websockets = lib.mkOption {
          default = false;
          type = lib.types.bool;
        };
      };

      name = "virtual-host";

      optional = [
        "basicAuthSecret"
        "group"
        "homepage"
        "icon"
        "label"
        "maxBodySize"
        "oidc"
        "port"
        "proxyTimeout"
        "upstreamHost"
        "url"
      ];
    };
  };
}

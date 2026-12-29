{ inputs, ... }: {
  flake-file.inputs.authentik-nix = {
    url = "github:nix-community/authentik-nix";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  my.authentik =
    {
      global ? false,
    }:
    { host, ... }:
    let
      # Unlike every other service's `global` (an ADDITIONAL alias alongside its host-scoped name -
      # see virtual-host.nix), Authentik's own identity is baked into every OIDC issuer URL,
      # redirect URI, and the Terraform provider's target - having it answer on two different
      # names would mean picking one as canonical anyway. So `global` here SWITCHES Authentik's
      # actual served hostname to the bare domain instead of merely aliasing it there; the
      # host-scoped name stops being served at all. `config.services.authentik.nginx.host`
      # (`nixos` below) is this exact value, and other aspects that need Authentik's URL
      # (immich.nix/nextcloud.nix/seerr.nix) read it from there rather than re-deriving it.
      url = if global then "auth.${host.domain}" else "auth.${host.name}.${host.domain}";
    in
    {
      # Authentik's Postgres DB (authentik-nix's `createDatabase`, on the root disk) is the only
      # copy of every account, passkey, and group membership - none of which is in this config.
      # This dataset holds nothing itself: its `postgres` gives it `restore-authentik`, which puts
      # that database back from the cluster's offsite backup (backup.nix).
      dataset = {
        backup.restoreUnits = [
          "authentik"
          "authentik-worker"
        ];

        name = "authentik";
        pool = "metalminds";
        postgres = "authentik";
      };

      # Its HTTP/HTTPS servers and its metrics server on [::], and its worker's server on [::1]:9001
      # (its defaults: nothing here sets them).
      listen-port =
        map
          (port: {
            inherit port;
            name = "auth";
          })
          [
            9000
            9001
            9300
            9443
          ];

      nixos =
        {
          config,
          lib,
          pkgs,
          virtual-host,
          ...
        }:
        {
          imports = [ (inputs.authentik-nix.nixosModules.default or { }) ];

          # `host.lan-ip` (den.nix) is optional in the host schema - only harmony declares one right
          # now, and only harmony includes `my.authentik`, but neither of those is enforced anywhere.
          # Without this, a host missing it would fail evaluation on the bare `host.lan-ip` reference
          # below with Nix's own generic "attribute 'lan-ip' missing" error, with nothing pointing at
          # WHY this aspect needs one.
          assertions = [
            {
              assertion = host ? lan-ip;
              message = "my.authentik requires host.lan-ip (modules/den.nix) - it pins Authentik's own hostname to it on-box, working around its public AAAA record being unreachable from itself (see the `networking.hosts` assignment below).";
            }
          ];

          # Public DNS for this hostname resolves off-box; on-box callers (immich.nix/nextcloud.nix/
          # seerr.nix's own OIDC config, and jellyfin.nix's Jellyfin Security - anything using `oidc` on a
          # `virtual-host`, see virtual-host.nix) hit it too and hairpin through the router - or
          # worse, as when this host's AAAA record still pointed at an address that's unreachable from
          # harmony (dns.nix made the records IPv4-only since), causing an on-box HTTP client that
          # tries IPv6 first (confirmed for both the
          # old Jellyfin SSO plugin's OIDC discovery fetch and, previously, coolwsd - see nextcloud.nix's
          # own identical `networking.hosts` comment) to hang for its full request timeout rather
          # than fail fast, instead of falling back to the working IPv4 path. Pinning to loopback
          # here sidesteps both problems for every on-box self-reference to Authentik specifically
          # (rather than each individual consumer aspect re-fixing it against its own target, the way
          # nextcloud.nix does for itself); nginx still serves the right vhost by Host header, over
          # the real Let's Encrypt cert. External browsers use public DNS and are unaffected.
          #
          # `host.lan-ip` (not `127.0.0.1`, unlike nextcloud.nix's own version of this fix): chosen for
          # the old Jellyfin SSO plugin, whose SSRF guard refused loopback but allowed RFC 1918
          # addresses. Its replacement, Jellyfin Security, signs in fine with it; whether it would
          # accept loopback is untested, so keep the LAN IP. Still unambiguously on-box: nginx binds
          # every interface, so it answers here the same as it would on 127.0.0.1.
          networking.hosts.${host.lan-ip} = [ url ];

          services = {
            authentik = {
              enable = true;
              environmentFile = config.age.secrets."authentik.env".path;

              nginx = {
                enable = true;
                enableACME = true;
                host = url;
              };

              settings = {
                disable_startup_analytics = true;

                # Global email backend, for everything that sends mail WITHOUT its own stage-level SMTP
                # config - notably the admin UI's "Send via email" on an invitation. Left unset, Authentik
                # falls back to localhost:25, where harmony's own MTA refuses to relay to outside domains
                # ("454 4.7.1 Relay access denied"), so every such email silently failed in the worker.
                # Same Mailgun mailbox as the email-OTP stage below; the password comes in through
                # `authentik.env` as AUTHENTIK_EMAIL__PASSWORD rather than here, keeping it out of the
                # world-readable store.
                email = {
                  from = "authentik@${host.domain}";
                  host = "smtp.mailgun.org";
                  port = 587;
                  use_tls = true;
                  username = "authentik@${host.domain}";
                };
              };
            };

            # nginx.nix forces `HttpOnly` onto every proxied cookie, but Authentik's frontend needs to
            # read its CSRF cookie via JavaScript (it echoes the value back as the X-Authentik-Csrf
            # header). With HttpOnly forced on, that read fails and Authentik rejects the empty token
            # with "CSRF token ... incorrect length". Reset the cookie rewrite for this vhost only.
            nginx.virtualHosts = {
              ${url} = {
                extraConfig = ''
                  proxy_cookie_path / /;
                '';

                # Serves every `virtual-host.icon` given as a local file (virtual-host.nix) - an icon with
                # no suitable public URL, e.g. one recoloured to follow light/dark mode - at
                # `/app-icons/<name>.svg` on Authentik's own vhost, where both `meta_icon` below and
                # homepage.nix point. Authentik's vhost because it's always public (it serves the login
                # page): an icon on a `protected` service's own vhost would sit behind the login it's
                # shown on. A `location` of its own, so the auth/proxy config of `/` doesn't apply.
                locations."/app-icons/".alias = "${
                  pkgs.linkFarm "authentik-app-icons" (
                    map (vh: {
                      name = "${vh.name}.svg";
                      path = vh.icon;
                    }) (lib.filter (vh: builtins.isPath (vh.icon or null)) virtual-host)
                  )
                }/";
              };
            }
            # The bare domain has nothing of its own to serve, so it sends visitors to the login page
            # (path and query intact). 308 like nginx.nix's legacy-domain redirects, so a non-GET
            # request keeps its method. Its DNS record is in `terranix` below.
            // lib.optionalAttrs global {
              ${host.domain} = {
                enableACME = true;

                # nginx.nix's site-wide HSTS header carries `includeSubdomains`. Sent from the apex,
                # it would make browsers refuse plain HTTP on every `*.${host.domain}` for a year,
                # tailnet names under `ts.` included. A server-level `add_header` replaces every
                # inherited one, so the rest of nginx.nix's headers are repeated here (nixpkgs' gixy
                # check rejects the config otherwise).
                extraConfig = ''
                  add_header Strict-Transport-Security "max-age=31536000";
                  add_header 'Referrer-Policy' 'origin-when-cross-origin';
                  add_header X-Frame-Options DENY;
                  add_header X-Content-Type-Options nosniff;
                '';

                forceSSL = true;
                globalRedirect = url;
                redirectCode = 308;
              };
            };
          };
        };

      secrets = { secrets, ... }: {
        # Authentik's own Mailgun mailbox (mailgun.nix owns the `mailgun_domain` this credential is
        # created under) - the email-OTP stage below sends through it. Generated, not external, and
        # `settings.terraform = "variable"` since the Mailgun API has to persist it, same reasoning
        # as `authentik-token` above. 21 bytes (not the usual 32/60 elsewhere in this file) because
        # Mailgun's own credential API caps passwords at 32 CHARACTERS - base64 of 32 bytes runs to
        # ~44 with padding, which Mailgun's API rejected outright ("Password is too long"); 21 is
        # divisible by 3, so base64 encodes it as an even 28 characters with no padding, comfortably
        # under the cap while still well past any reasonable brute-force floor.
        authentik-mailgun-smtp-password = {
          generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -base64 21";
          settings.terraform = "variable";
        };

        authentik-secret-key = {
          generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -base64 60";
          intermediary = true;
        };

        # Consumed both by `authentik.env` below (so Authentik mints it as `akadmin`'s API token
        # on first boot, under the DIFFERENT env var name that bootstrap mechanism expects) and,
        # via `settings.terraform = true;`, by Terraform (as `AUTHENTIK_TOKEN`)
        # - see the `terranix` field's comment for why a bootstrap token rather than a UI-created
        # one.
        authentik-token = {
          generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 32";
          settings.terraform = true;
        };

        "authentik.env".generator = {
          dependencies = { inherit (secrets) authentik-mailgun-smtp-password authentik-secret-key authentik-token; };

          script =
            {
              lib,
              decrypt,
              deps,
              ...
            }:
            ''
              printf 'AUTHENTIK_EMAIL__PASSWORD=%s\n' "$(${decrypt} ${lib.escapeShellArg deps.authentik-mailgun-smtp-password.file})"
              printf 'AUTHENTIK_SECRET_KEY=%s\n' "$(${decrypt} ${lib.escapeShellArg deps.authentik-secret-key.file})"
              printf 'AUTHENTIK_BOOTSTRAP_TOKEN=%s\n' "$(${decrypt} ${lib.escapeShellArg deps.authentik-token.file})"
            '';
        };

        # Comes from Discord's own developer dashboard, so - unlike the generated secrets above -
        # this uses `rekeyFile` and needs a one-time `agenix edit` (see the `terranix` field's
        # comment for where the value comes from), same as
        # `cloudflare-api-token`. `settings.terraform = "variable";`
        # (not `= true;`) because it's only ever consumed as a Terraform `variable`, never by a
        # NixOS service directly - see modules/terranix.nix's header comment on the two modes.
        discord-client-secret = {
          rekeyFile = ../../../secrets/discord-client-secret.age;
          settings.terraform = "variable";
        };
      };

      # SSO-as-code, managed via terranix (Nix -> Terraform config, see modules/terranix.nix) and
      # the authentik Terraform provider - see dns.nix/meraki.nix for the general pattern
      # (`nix run .#<host>-tf[.plan|.destroy]`, `nix develop .#<host>-tf`,
      # `nix build .#<host>-tf.config`).
      #
      # Every OTHER service's `protected = true;` (see virtual-host.nix) already makes nginx.nix
      # gate that vhost behind Authentik's embedded outpost (`auth_request
      # /outpost.goauthentik.io/auth/nginx`) - but that snippet only WORKS once Authentik itself
      # has a matching Proxy Provider + Application for that hostname, and the embedded outpost
      # has been told to serve it. Until now that pairing was manual (Applications > Providers in
      # the UI); this block generates one `forward_single`-mode provider + application + outpost
      # attachment per `protected` virtual host straight from the SAME attribute data nginx.nix already
      # consumes, so a service can't end up `protected` in nginx but unconfigured in Authentik (or
      # vice versa).
      #
      # Auth: the provider needs an Authentik API token (AUTHENTIK_TOKEN env var - never written
      # into the generated config or Terraform state) and the server URL (not secret, set directly
      # below). Rather than click out a token in the UI, this reuses Authentik's own
      # AUTHENTIK_BOOTSTRAP_TOKEN mechanism (see `services.authentik.environmentFile` below): on
      # Authentik's FIRST boot only, it creates the `akadmin` superuser with that exact token
      # already valid for the API - `authentik-token` below is that same value, flagged
      # `settings.terraform = true;` (modules/terranix.nix) so it lands as `AUTHENTIK_TOKEN` in
      # harmony's generated Terraform env automatically. Run `agenix generate -a && agenix rekey -a`
      # once, `nixos-rebuild switch` harmony so the bootstrap actually runs, and `nix run
      # .#harmony-tf*` just works from then on - no manual `agenix -d | source` step to remember.
      #
      # Because the bootstrap only fires once, rotating `authentik-token` later (e.g. `agenix
      # edit`) does NOT rotate the live API token - that would need a fresh akadmin token minted
      # from the UI (Directory > Tokens) and swapped in by hand, same as any other
      # already-bootstrapped credential.
      #
      # `forward_single` (one provider/application per hostname, matched by the outpost via the
      # request's Host header) rather than `forward_domain` (one shared provider for a whole
      # cookie-domain) because nginx.nix's `protected` snippet is already per-vhost and generic -
      # this mirrors that shape 1:1, and keeps each service's access policy independently
      # assignable later instead of all-or-nothing for the domain.
      #
      # `resource.authentik_outpost.embedded` manages Authentik's own built-in outpost (created
      # automatically, named "authentik Embedded Outpost") directly, IMPORTED rather than created -
      # recreating it would conflict with the instance that already exists out of the box. One-time
      # setup, once per Authentik instance (`nix develop .#<host>-tf`, with `AUTHENTIK_TOKEN`
      # sourced same as any other apply):
      #
      #   uuid=$(curl -s -H "Authorization: Bearer $AUTHENTIK_TOKEN" \
      #     "https://${url}/api/v3/outposts/instances/?search=embedded" | jq -r '.results[0].pk')
      #   tofu import authentik_outpost.embedded "$uuid"
      #
      # This is `authentik_outpost_provider_attachment` deliberately AVOIDED, not merely an
      # alternative - that resource's Create/Delete always `PATCH
      # /api/v3/outposts/instances/{id}/` (its own `Update` is unimplemented; both its fields are
      # `ForceNew`), and that PATCH 404/405s against the embedded outpost on multiple real Authentik
      # versions (see goauthentik/terraform-provider-authentik#341) - a big enough footgun that
      # every independent report in that issue converged on managing `authentik_outpost` directly
      # instead, which is what this does. UNLIKE the per-service resources above,
      # `protocol_providers` here is the outpost's ENTIRE provider list in one shot - the same
      # "replaces everything" shape as `meraki_networks_appliance_firewall_port_forwarding_rules`
      # (see meraki.nix) - so any provider attached to this outpost through the UI, outside the
      # `protected` mechanism below, gets silently removed on the next apply.
      #
      # Social login (`authentik_source_oauth` below) is a DIFFERENT thing from the `protected`
      # forward-auth above: it's an identity SOURCE (an extra "Log in with ..." button on
      # Authentik's own login page), not a per-service Provider/Application. Discord
      # (discord.nix is just the desktop client, there's no self-hosted server to front) doesn't
      # get gated behind Authentik; this only lets people who already have a Discord account use
      # it to log into Authentik itself (and, once authenticated, whatever `protected` services
      # above already gate).
      #
      # Plex used to be a source here too (`authentik_source_plex`) - removed: its `redeem_token`
      # endpoint 405s in production for reasons that traced all the way down to Django's own
      # request dispatch working fine in-process (confirmed via `ak shell`'s test client) while
      # real ASGI traffic through the same code didn't, with nothing on this repo's end - nginx,
      # this config, URL routing - explaining the gap. Never confirmed working even before that:
      # the login identification stage's own `sources` list is what makes a source's button show
      # at all, and nothing populated it until this file's own login redesign, so there's no
      # evidence Plex login ever actually worked here. plex.nix (the Plex MEDIA SERVER's own
      # virtual host) is unrelated and untouched by this - always was, and stays, ungated.
      #
      # Native OIDC applications (`authentik_provider_oauth2` below) are a THIRD, distinct thing:
      # some services (Immich, Nextcloud, Seerr) have their own OIDC client built in and just need
      # Authentik to hand them a matching Provider + Application, rather than sitting behind
      # forward-auth at all - driven by the `oidc` field on `virtual-host` (virtual-host.nix) each
      # of those services' own aspect sets.
      #
      # Discord's credential and every `oidc`-tagged host's `client-secret` are RESOURCE
      # ATTRIBUTES here, not provider-level auth like AUTHENTIK_TOKEN above - Authentik's API has
      # to persist the actual value to work at all, so unlike everything else in this file, these
      # DO end up in Terraform's state file in plaintext once applied (an inherent Terraform
      # limitation, not something the env-var trick can route around). harmony-tf's state lives on
      # the `metalminds/terranix` dataset (and its offsite restic backup), no longer in git (#622),
      # though older encrypted copies remain in this public repo's history (#516).
      # modules/terranix.nix's `terraform.encryption` (contributed unconditionally for every host,
      # see its own comment) is what keeps these out of plaintext in every one of those copies;
      # `settings.terraform = "variable";` (below, on each secret) is just how their values reach
      # the `variable`s that encryption config wraps.
      #
      # The LOGIN experience (as opposed to everything above, which is all about what happens
      # AFTER a session exists) is a fourth, separate concern: which flow answers when someone
      # actually hits https://${url}/ or gets redirected here unauthenticated, set via
      # `authentik_brand.default.flow_authentication` below. Discord's source existing (above)
      # isn't enough on its own for its button to show - Authentik's identification stage has
      # its own `sources` list, populated below, that nothing else fills in.
      #
      # `login` is the new default: identification (a Discord button + a "Log in with a
      # passkey" link, no password field - omitting `password_stage` is what does that, per the
      # identification stage's own docs) -> an authenticator-validate stage restricted to the
      # `email` device class, standing in as the only "second" factor because there's no
      # password/first factor before it -> user-login. A user with no email-OTP device yet gets
      # walked straight through enrolling one (`not_configured_action = "configure"`) rather than
      # being blocked.
      #
      # `login-passkey` is the flow the identification stage's `passwordless_flow` link goes to -
      # WebAuthn-only, `not_configured_action = "deny"` (no inline enrollment mid-attempt; if you
      # don't have a passkey yet, this path just doesn't work, you fall back to the normal form).
      # Discoverable/resident WebAuthn credentials (the setup stage's `resident_key_requirement`
      # default of `preferred` already produces these) are what let this flow resolve the user
      # without an identification stage of its own - the credential itself carries the identity.
      #
      # `invite` is a fourth, "enrollment"-designated flow (not "authentication") - this is what
      # replaces Wizarr (formerly wizarr.nix, dropped entirely): redeemed at
      # `https://${url}/if/flow/invite/?itoken=<token>` for people without a Discord account.
      # The token itself comes from a fresh `authentik_stage_invitation` OBJECT, minted through
      # Directory > Invitations in the UI - NOT managed here, since the Terraform provider's own
      # `authentik_stage_invitation` RESOURCE is only the STAGE that gates the flow on some valid
      # token existing, with no fields for the token/expiry/single-use themselves. Same
      # "structure is code, individual instances are a manual UI action" split as
      # `jellyfin-api-key`/group membership above - just applied to invites instead of tokens/
      # memberships. No password field in its prompt stage: `login`'s own identification stage
      # (above) has no `password_stage`, so a password set here would be write-only, never
      # actually usable to log back in. Instead its own `invite-webauthn-setup` binding reuses
      # `authentik_stage_authenticator_webauthn.setup` - the SAME object the self-service card
      # points at - to force enrolling a passkey right inside the enrollment flow, exactly like
      # `authentik_stage_user_login.default` is reused across three flows above; `login-passkey`
      # becomes the invited user's real way back in. `create_users_group` drops them straight into
      # the `user` group (above), the same one every `open-groups` application's own policy binding
      # already grants access to - so finishing this flow hands out exactly what Wizarr used to for
      # Jellyfin/Seerr. It does NOT touch Plex: Wizarr's Plex invites went through Plex's own
      # sharing API, and plex.nix's virtual host was never behind Authentik to begin with - Plex
      # access goes back to a manual "Invite a Friend" action on plex.tv.
      #
      # `webauthn-setup`/`email-otp-setup` are tiny `stage_configuration` flows whose only job is
      # to be pointed at by their stage's own `configure_flow` - that's what makes "Set up a
      # passkey"/"Change sign-in email" show up as self-service cards in a user's own Account
      # settings, the same mechanism Authentik's own default TOTP setup uses.
      #
      # `admin-password-login` is the password break-glass the user asked to keep, deliberately
      # NOT linked from anywhere and NOT what the brand defaults to - reachable only by bookmarking
      # `https://${url}/if/flow/admin-password-login/` directly, and gated to the `admin` group by
      # its own `authentik_policy_binding` (flows, like applications, are a valid `target` for
      # policy bindings - not just an authentik_application quirk). Its own MFA validate stage
      # uses `not_configured_action = "skip"` rather than `configure`/`deny` - an admin who hasn't
      # enrolled a device yet still gets in on password alone rather than being locked out of their
      # own break-glass path.
      #
      # None of this DELETES Authentik's own built-in `default-authentication-flow` - it just stops
      # being the brand's default. It stays fully reachable at
      # `https://${url}/if/flow/default-authentication-flow/` (password + whatever MFA is already
      # enrolled there) for as long as it exists, same as the akadmin bootstrap token - two more
      # ways back in besides `admin-password-login` if any of the above is ever misconfigured.
      #
      # `authentik_brand.default` itself has to be IMPORTED, same one-time dance as
      # `authentik_outpost.embedded` above (Authentik creates its own default Brand automatically,
      # Terraform can't compete with that by creating a second one) - find its live `domain`/uuid
      # first and set `domain` below to match EXACTLY (an import with a mismatched `domain` would
      # have `apply` try to change it), then import:
      #
      #   curl -s -H "Authorization: Bearer $AUTHENTIK_TOKEN" "https://${url}/api/v3/core/brands/?default=true" | jq '.results[0] | {pk, domain}'
      #   tofu import authentik_brand.default "$pk"
      #
      # Do this LAST, after everything else above has already applied cleanly - it's the one step
      # that actually flips real users over to the new `login` flow.
      terranix =
        { lib, virtual-host, ... }:
        let
          # The ACTUAL deployed Authentik server version - NOT `pkgs.authentik.version` (nixpkgs'
          # own unrelated built-in package; this repo deploys via authentik-nix instead, see this
          # file's own `imports` above). authentik-nix builds Authentik from source, pinned via its
          # OWN `authentik-src` input to a `github:goauthentik/authentik/version/<X>` ref - that
          # version string isn't exposed as a flake OUTPUT (it's a private `let`-binding inside
          # authentik-nix's own flake.nix, unreachable from here), so this reads it straight out of
          # THIS repo's own committed flake.lock instead: `nodes.authentik-nix.inputs.authentik-src`
          # is the LOCKED node name for that transitive input, and `nodes.<that>.original.ref` is
          # the exact ref string authentik-nix's own flake.lock pinned it to - the same standard
          # pattern used to read any transitive flake input's locked metadata as plain data, rather
          # than trying to reach it as a Nix expression (which, for a `flake = false` input, only
          # gets you the fetched source tree, not its own metadata as attributes).
          authentikVersion =
            let
              authentikSrcNodeName = flakeLock.nodes.authentik-nix.inputs.authentik-src;
              flakeLock = builtins.fromJSON (builtins.readFile ../../../flake.lock);
            in
            lib.removePrefix "version/" flakeLock.nodes.${authentikSrcNodeName}.original.ref;

          # WHO may reach an application. An application with NO bindings is open to every
          # authenticated user, which - combined with the Discord source below being able to
          # ENROLL brand-new accounts - would otherwise mean a stranger's Discord account reaching
          # every service here. So every application gets at least the `admin` binding, and only
          # `open-groups` ones additionally get `user`.
          #
          # Two bindings on one application are OR, not AND: `authentik_application`'s
          # `policy_engine_mode` defaults to `any`, so an `admin` member still reaches an
          # `open-groups` app they're not a `user` member of. `target` is the application's `uuid`,
          # NOT its `id` - the provider's own group-binding example spells this out.
          binding-entries-for =
            app-key: vh:
            lib.imap0 (
              index: group-name:
              lib.nameValuePair "${app-key}-${group-name}" {
                group = "\${authentik_group.${group-name}.id}";
                order = index;
                target = "\${authentik_application.${app-key}.uuid}";
              }
            ) ([ "admin" ] ++ lib.optional (lib.elem (vh.group or null) open-groups || vh.open or false) "user");
          # Discord: create an OAuth2 app at https://discord.com/developers/applications, copy its
          # Client ID below (not secret - it's public in every OAuth redirect), put the Client
          # Secret in the `discord-client-secret` age file (one-time `agenix edit
          # secrets/discord-client-secret.age`, then `agenix rekey -a`), and add
          # `https://${url}/source/oauth/callback/discord/` as that app's OAuth2 redirect URI.
          discord-client-id = "1525363641598083102";
          hostname-of = vh: vh.url or "${vh.name}.${host.name}.${host.domain}";
          # Every hostname a `global` virtual-host actually answers on: its own (derived or
          # overridden) name, plus the canonical `<name>.<domain>` too - see virtual-host.nix's
          # `oidc` field comment for why both need a redirect URI registered, not just one.
          # `unique` because a `global` host whose `url` override IS already the canonical name
          # (storyteller.nix) would otherwise register every redirect URI twice.
          hostnames-of = vh: lib.unique ([ (hostname-of vh) ] ++ lib.optional (vh.global or false) "${vh.name}.${host.domain}");
          # Reuses each service's own `virtual-host.icon` (virtual-host.nix) rather than picking
          # Authentik icons separately, translating Homepage's icon shorthands into the plain URL
          # Authentik's `meta_icon` expects. Only the forms actually in use are handled - an
          # absolute URL as-is, a local file as served by the `/app-icons/` location above,
          # "mdi-<name>" via jsdelivr's @mdi/svg CDN, and a bare dashboard-icons filename (`.svg` or
          # `.png`, each from its own folder there) - so an icon written in one of Homepage's OTHER
          # shorthands (`si-`, `sh-`) fails loudly here instead of silently landing on a broken image.
          icon-url-of =
            vh:
            let
              inherit (vh) icon;
            in
            if builtins.isPath icon then
              "https://${url}/app-icons/${vh.name}.svg"
            else if lib.hasPrefix "https://" icon then
              icon
            else if lib.hasPrefix "mdi-" icon then
              "https://cdn.jsdelivr.net/npm/@mdi/svg/svg/${lib.removePrefix "mdi-" icon}.svg"
            else if lib.hasSuffix ".svg" icon then
              "https://cdn.jsdelivr.net/gh/homarr-labs/dashboard-icons/svg/${icon}"
            else if lib.hasSuffix ".png" icon then
              "https://cdn.jsdelivr.net/gh/homarr-labs/dashboard-icons/png/${icon}"
            else
              throw "my.authentik: don't know how to turn icon \"${icon}\" into a meta_icon URL";
          # The hostname an Authentik tile opens: the canonical `<name>.<domain>` whenever the
          # service has one (`global`), else its own. Only OIDC apps use it - a `forward_single`
          # proxy provider answers on its one `external_host` alone (the outpost 500s on any other
          # name), so a protected host's tile has to stay on `hostname-of`.
          launch-hostname-of = vh: if vh.global or false then "${vh.name}.${host.domain}" else hostname-of vh;
          oidc-hosts = lib.filter (vh: vh ? oidc) virtual-host;
          # The `group`s (virtual-host.nix) whose applications everyone gets, rather than just
          # `admins` - the same strings the Homepage dashboard and Authentik's library file these
          # services under, so a service moving between sections moves its access with it.
          open-groups = [
            "Media"
            "Personal"
          ];
          protected-hosts = lib.filter (vh: vh.protected or false) virtual-host;
          # Mirrors `env-var-for` (modules/terranix.nix) exactly - the `TF_VAR_` prefix a
          # `settings.terraform = "variable";` secret surfaces under is added programmatically
          # there, not baked into the secret's name, so the Terraform `variable` it populates is
          # just this transform of the secret's own name. Also used for every `oidc`-tagged virtual
          # host's own `client-secret` below, so all of these stay derived from one place instead
          # of hand-typed twice per secret.
          tf-var-name-of = secret: lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] secret);
        in
        # `lib.foldl' lib.recursiveUpdate`, not `//` - every branch below declares a top-level
        # `resource`/`data` attrset, and `//` only shallow-merges, which would make each later
        # branch silently clobber the earlier ones' resources instead of adding to them.
        lib.foldl' lib.recursiveUpdate
          {
            data.authentik_flow = {
              default-authorization-flow.slug = "default-provider-authorization-implicit-consent";
              default-invalidation-flow.slug = "default-provider-invalidation-flow";
              # Distinct from the provider-authorization flow above - these are Authentik's built-in
              # flows for external identity SOURCES (Discord/etc.), not Providers.
              default-source-authentication.slug = "default-source-authentication";
              default-source-enrollment.slug = "default-source-enrollment";
            };

            # `token` isn't set here - the provider reads it from AUTHENTIK_TOKEN (see above); `url`
            # isn't secret, so it's set directly rather than round-tripped through an env var.
            provider.authentik.url = "https://${url}";

            resource = {
              # Imported once - see the comment above `terranix =` for the discovery + import
              # commands. `domain` MUST match the live default brand's own value exactly, or apply
              # will try to change it.
              #
              # `flow_authentication`/`passwordless_flow`/`configure_flow` below all need a
              # NEWLY-CREATED flow's `.uuid`, not `.id` - unlike the pre-existing `data.authentik_flow.*.id`
              # references elsewhere in this file (those are DATA sources, looked up by slug, and
              # apparently tolerant of either form), a `resource "authentik_flow"`'s own `.id`
              # attribute is its SLUG, not its pk - confirmed the hard way: Authentik's API rejected
              # the literal string "login" ("is not a valid UUID") for exactly these three fields,
              # which are strict foreign keys server-side. `authentik_flow_stage_binding.target`
              # already got this right (matching the provider's own example).
              #
              # `ignore_changes` below is load-bearing, not decoration: this resource only exists to
              # manage `flow_authentication` on the brand Authentik already created for itself -
              # every other field it has live (branding_favicon/branding_logo, and critically
              # flow_invalidation/flow_user_settings - the latter is what makes the Account page,
              # and this feature's own passkey/email-OTP self-service cards, reachable at all) is
              # something this config never set and has no opinion on. Without `ignore_changes`,
              # omitting them from config doesn't mean "leave alone" - Terraform reads it as "should
              # be unset" and nulls them out on the very first apply after import, confirmed by a
              # real plan doing exactly that.
              authentik_brand.default = {
                default = true;
                domain = "authentik-default";
                flow_authentication = "\${authentik_flow.login.uuid}";
                # Where a device-flow client (logseq-server.nix) sends its user to confirm the
                # sign-in. Without one, `/application/o/device` 404s for EVERY provider ("Brand has
                # no device code flow configured") - it's brand-wide, not per-provider. Harmless for
                # every other provider: a device-code request still needs that provider's own
                # `grant_types` to list the grant.
                flow_device_code = "\${authentik_flow.device-code.uuid}";

                lifecycle.ignore_changes = [
                  "branding_favicon"
                  "branding_logo"
                  "flow_invalidation"
                  "flow_user_settings"
                ];
              };

              # See the login-design comment above `terranix =` for what each of these is for.
              authentik_flow = {
                admin-password-login = {
                  designation = "authentication";
                  name = "admin-password-login";
                  slug = "admin-password-login";
                  title = "Sign in with a password";
                };

                # The brand's device-code flow (`flow_device_code` above). Deliberately stage-less:
                # Authentik plans it with `allow_empty_flows` and appends its own code-entry stage,
                # and the link a client shows (`verification_uri_complete`) carries the code, which
                # skips even that and goes straight to the provider's own authorization flow - where
                # the normal login (and its application bindings) happens.
                device-code = {
                  designation = "stage_configuration";
                  name = "device-code";
                  slug = "device-code";
                  title = "Connect a device";
                };

                email-otp-setup = {
                  designation = "stage_configuration";
                  name = "email-otp-setup";
                  slug = "email-otp-setup";
                  title = "Set up email sign-in codes";
                };

                invite = {
                  designation = "enrollment";
                  name = "invite";
                  slug = "invite";
                  title = "Create your account";
                };

                login = {
                  designation = "authentication";
                  name = "login";
                  slug = "login";
                  title = "Sign in";
                };

                login-passkey = {
                  designation = "authentication";
                  name = "login-passkey";
                  slug = "login-passkey";
                  title = "Sign in with a passkey";
                };

                webauthn-setup = {
                  designation = "stage_configuration";
                  name = "webauthn-setup";
                  slug = "webauthn-setup";
                  title = "Set up a passkey";
                };
              };

              authentik_flow_stage_binding = {
                admin-identification = {
                  order = 10;
                  stage = "\${authentik_stage_identification.admin.id}";
                  target = "\${authentik_flow.admin-password-login.uuid}";
                };

                admin-mfa-validate = {
                  order = 30;
                  stage = "\${authentik_stage_authenticator_validate.admin-mfa.id}";
                  target = "\${authentik_flow.admin-password-login.uuid}";
                };

                admin-password = {
                  order = 20;
                  stage = "\${authentik_stage_password.admin.id}";
                  target = "\${authentik_flow.admin-password-login.uuid}";
                };

                admin-user-login = {
                  order = 40;
                  stage = "\${authentik_stage_user_login.default.id}";
                  target = "\${authentik_flow.admin-password-login.uuid}";
                };

                email-otp-setup = {
                  order = 10;
                  stage = "\${authentik_stage_authenticator_email.otp.id}";
                  target = "\${authentik_flow.email-otp-setup.uuid}";
                };

                invite-invitation = {
                  order = 10;
                  stage = "\${authentik_stage_invitation.invite.id}";
                  target = "\${authentik_flow.invite.uuid}";
                };

                invite-prompt = {
                  order = 20;
                  stage = "\${authentik_stage_prompt.invite.id}";
                  target = "\${authentik_flow.invite.uuid}";
                };

                invite-user-login = {
                  order = 50;
                  stage = "\${authentik_stage_user_login.default.id}";
                  target = "\${authentik_flow.invite.uuid}";
                };

                invite-webauthn-setup = {
                  order = 40;
                  stage = "\${authentik_stage_authenticator_webauthn.setup.id}";
                  target = "\${authentik_flow.invite.uuid}";
                };

                invite-write = {
                  order = 30;
                  stage = "\${authentik_stage_user_write.invite.id}";
                  target = "\${authentik_flow.invite.uuid}";
                };

                login-email-otp = {
                  order = 20;
                  stage = "\${authentik_stage_authenticator_validate.email-otp.id}";
                  target = "\${authentik_flow.login.uuid}";
                };

                login-identification = {
                  order = 10;
                  stage = "\${authentik_stage_identification.login.id}";
                  target = "\${authentik_flow.login.uuid}";
                };

                login-user-login = {
                  order = 30;
                  stage = "\${authentik_stage_user_login.default.id}";
                  target = "\${authentik_flow.login.uuid}";
                };

                passkey-user-login = {
                  order = 20;
                  stage = "\${authentik_stage_user_login.default.id}";
                  target = "\${authentik_flow.login-passkey.uuid}";
                };

                passkey-validate = {
                  order = 10;
                  stage = "\${authentik_stage_authenticator_validate.passkey.id}";
                  target = "\${authentik_flow.login-passkey.uuid}";
                };

                webauthn-setup = {
                  order = 10;
                  stage = "\${authentik_stage_authenticator_webauthn.setup.id}";
                  target = "\${authentik_flow.webauthn-setup.uuid}";
                };
              };

              # Groups live here rather than on the services that consume them: they're a DIRECTORY
              # concept (authentik.nix owns every `authentik_*` resource, the way dns.nix owns every
              # `cloudflare_*` one), and three unrelated things key off them already - the application
              # bindings below, Storyteller's group-to-permission mapping, and Nextcloud's group
              # provisioning. All match on the group's NAME (Authentik's default `profile` scope emits
              # `groups` as a list of names - see the `oidc-defaults` comment below), so renaming one
              # is a breaking change for whatever maps it.
              #
              # "admin" is SINGULAR because it isn't free to rename: Nextcloud grants administrator
              # rights to exactly the group whose gid is `admin`, and user_oidc's group provisioning
              # creates each Nextcloud group under the claim value verbatim (see nextcloud.nix), with
              # no mapping layer in between - "admins" would provision a Nextcloud group named
              # "admins" that confers nothing. "user" is singular only to match it; nothing external
              # constrains that one.
              #
              # MEMBERSHIP is deliberately not managed here: the `users` FIELD on `authentik_group`
              # (not to be confused with the group named `user`) is `Optional` AND `Computed` in the
              # Terraform provider, so omitting it means "leave whatever's there alone" rather than
              # "empty it" - unlike `authentik_outpost`'s `protocol_providers` above, which really
              # does replace the whole list. Accounts arrive by Discord enrollment and don't
              # exist in this config, so assign people through Authentik's UI (Directory > Groups)
              # and applies won't fight you over it.
              authentik_group = lib.genAttrs [ "admin" "user" ] (name: {
                inherit name;
              });

              # Restricts the break-glass flow to the `admin` group, same as every application's
              # own binding above - without this, anyone who finds/bookmarks the URL could attempt
              # a password login against it.
              authentik_policy_binding.admin-password-login-gate = {
                group = "\${authentik_group.admin.id}";
                order = 0;
                target = "\${authentik_flow.admin-password-login.uuid}";
              };

              authentik_source_oauth.discord = {
                authentication_flow = "\${data.authentik_flow.default-source-authentication.id}";
                consumer_key = discord-client-id;
                consumer_secret = "\${var.${tf-var-name-of "discord-client-secret"}}";
                enrollment_flow = "\${data.authentik_flow.default-source-enrollment.id}";
                name = "Discord";
                provider_type = "discord";
                slug = "discord";
              };

              # SMTP identity is Authentik's own Mailgun mailbox (secrets above, mailgun.nix owns
              # the underlying `mailgun_domain`) - `use_global_settings = false` predates the global
              # email backend (`services.authentik.settings.email` above) pointing at the same mailbox;
              # both now send identically, this one just doesn't depend on it.
              # `from_address`/`username` are built directly from `host.domain` rather than reading
              # `mailgun_domain_credential.authentik-otp`'s own attributes - despite what its docs
              # claim, the real v0.10.0 schema (confirmed via `tofu providers schema -json`) has no
              # `email` output, only `domain`/`login`/`password`/`region`/`id`. Since `login` and
              # `domain` are both values WE set below, not ones the API computes, reconstructing the
              # address here is equivalent and doesn't depend on an attribute that doesn't exist.
              #
              # `subject`/`template` are set explicitly, NOT left at the Terraform provider's own
              # documented defaults ("authentik" / `email/password_reset.html`) - those are simply
              # WRONG for this resource, confirmed against Authentik's actual Django model
              # (authentik/stages/authenticator_email/models.py: `subject` really defaults to
              # "authentik Sign-in code", `template` to `EmailTemplates.EMAIL_OTP` =
              # `email/email_otp.html`). The provider schema's stated default looks copy-pasted from
              # the OLDER, unrelated `authentik_stage_email` resource, whose actual default template
              # genuinely IS `password_reset.html`. Omitting these sent the wrong one, which is
              # exactly the "reset password"-looking email that surfaced this.
              authentik_stage_authenticator_email.otp = {
                configure_flow = "\${authentik_flow.email-otp-setup.uuid}";
                from_address = "authentik@${host.domain}";
                host = "smtp.mailgun.org";
                name = "email-otp";
                password = "\${mailgun_domain_credential.authentik-otp.password}";
                port = 587;
                subject = "authentik Sign-in code";
                template = "email/email_otp.html";
                use_global_settings = false;
                use_tls = true;
                username = "authentik@${host.domain}";
              };

              authentik_stage_authenticator_validate = {
                admin-mfa = {
                  device_classes = [
                    "webauthn"
                    "totp"
                    "static"
                  ];

                  name = "admin-mfa-validate";
                  # Not `configure`/`deny` - the break-glass path stays usable on password alone
                  # for an admin who hasn't enrolled an MFA device yet.
                  not_configured_action = "skip";
                };

                email-otp = {
                  configuration_stages = [ "\${authentik_stage_authenticator_email.otp.id}" ];
                  device_classes = [ "email" ];
                  name = "email-otp-validate";
                  not_configured_action = "configure";
                };

                passkey = {
                  device_classes = [ "webauthn" ];
                  name = "passkey-validate";
                  not_configured_action = "deny";
                };
              };

              authentik_stage_authenticator_webauthn.setup = {
                configure_flow = "\${authentik_flow.webauthn-setup.uuid}";
                name = "webauthn-setup";
              };

              authentik_stage_identification = {
                admin = {
                  case_insensitive_matching = true;
                  name = "admin-password-identification";
                  # Set (unlike `login` above), so the password prompt appears inline on this stage
                  # rather than as a separate later one.
                  password_stage = "\${authentik_stage_password.admin.id}";

                  user_fields = [
                    "username"
                    "email"
                  ];
                };

                login = {
                  case_insensitive_matching = true;
                  name = "login-identification";
                  # No `password_stage` - the password prompt simply doesn't appear.
                  passwordless_flow = "\${authentik_flow.login-passkey.uuid}";
                  # Just Discord - see the comment above `terranix =` for why Plex isn't here.
                  sources = [ "\${authentik_source_oauth.discord.uuid}" ];

                  user_fields = [
                    "username"
                    "email"
                  ];
                };
              };

              # See the `invite` flow's own comment above `terranix =` for why the actual invite
              # tokens aren't managed here - this resource is only the STAGE that gates the flow.
              authentik_stage_invitation.invite = {
                # The provider's own default - spelled out anyway since it's the entire point of
                # gating this flow at all: `true` would let anyone hit
                # `https://${url}/if/flow/invite/` and create an account with no token at all.
                continue_flow_without_invitation = false;
                name = "invite";
              };

              authentik_stage_password.admin = {
                backends = [ "authentik.core.auth.InbuiltBackend" ];
                name = "admin-password";
              };

              # `fields` reference `field_key`s Authentik treats specially - `UserWriteStage`
              # (below) reads "username"/"name"/"email" straight off the flow's prompt data onto
              # the new user it creates, the same convention Authentik's own built-in
              # default-enrollment-flow prompt uses. No "password" field - see the `invite` flow's
              # own comment above `terranix =` for why one would be write-only here.
              authentik_stage_prompt.invite = {
                fields = [
                  "\${authentik_stage_prompt_field.invite-username.id}"
                  "\${authentik_stage_prompt_field.invite-name.id}"
                  "\${authentik_stage_prompt_field.invite-email.id}"
                ];

                name = "invite-prompt";
              };

              authentik_stage_prompt_field = {
                invite-email = {
                  field_key = "email";
                  label = "Email";
                  name = "invite-email";
                  order = 30;
                  required = true;
                  type = "email";
                };

                invite-name = {
                  field_key = "name";
                  label = "Name";
                  name = "invite-name";
                  order = 20;
                  required = true;
                  type = "text";
                };

                invite-username = {
                  field_key = "username";
                  label = "Username";
                  name = "invite-username";
                  order = 10;
                  required = true;
                  type = "username";
                };
              };

              # A standalone object, not flow-scoped - reused via three separate
              # `authentik_flow_stage_binding`s below rather than duplicated per flow.
              #
              # `session_duration` overrides the provider default of `seconds=0` ("keep the
              # session until the browser session ends" - i.e. no explicit expiry at all, just
              # whatever the browser itself decides, which is what made logins feel like they
              # expired unpredictably fast). A month gives a real, explicit ceiling instead.
              authentik_stage_user_login.default = {
                name = "login-user-login";
                session_duration = "days=30";
              };

              # `create_users_as_inactive = false` - the provider's own default is `true`, which
              # would leave every invited account unable to log in until an admin flips it by
              # hand. `create_users_group`: drops the new user straight into the `user` group
              # above, matching what redeeming a Wizarr invite used to grant for Jellyfin/Seerr
              # (see the `invite` flow's own comment above `terranix =`). `user_type = "internal"`
              # (not the provider's own "external" default, which Authentik reserves for
              # source-provisioned/service accounts) since this really is a direct, first-class
              # Authentik user - the same kind an admin creates by hand in the UI.
              authentik_stage_user_write.invite = {
                create_users_as_inactive = false;
                create_users_group = "\${authentik_group.user.id}";
                name = "invite-write";
                user_creation_mode = "always_create";
                user_type = "internal";
              };

              # Cross-references `mailgun_domain.default`, defined in mailgun.nix's own `terranix`
              # field - see that file's header comment for why each consumer owns its own mailbox
              # rather than mailgun.nix owning them all.
              mailgun_domain_credential.authentik-otp = {
                domain = "\${mailgun_domain.default.name}";
                login = "authentik";
                password = "\${var.${tf-var-name-of "authentik-mailgun-smtp-password"}}";
              };
            };

            terraform.required_providers.authentik = {
              source = "goauthentik/authentik";
              # Unlike every other provider in this repo, goauthentik/authentik isn't just
              # generically safer pinned - the provider talks to Authentik's REST API directly, and
              # that API's shape tracks the SERVER's own release line (CalVer, `YEAR.MONTH.patch`),
              # not a stable long-term-compatible surface. Confirmed live: going fully unconstrained
              # once resolved provider v2026.8.0 against the actual deployed server (2026.5.6 at the
              # time), and EVERY `authentik_application`/`authentik_policy_binding` read then failed
              # ("no value given for required property pbm_uuid"/"expires") - the newer provider
              # expects response fields a 2026.5.x server doesn't return. Derived from
              # `authentikVersion` above (the exact version authentik-nix's OWN locked input builds
              # from `flake.lock`, not nixpkgs' unrelated `pkgs.authentik`) rather than hand-copied,
              # so this can never drift out of sync with whatever's actually deployed: a
              # `nix flake update authentik-nix` that moves the deployed server's own release line
              # re-derives this constraint on the next evaluation, no manual bump to remember.
              # `~> ${majorMinor}.0` (three components - a two-component `~> 2026.5` would still
              # permit a 2026.8.0-style jump) keeps this within the server's own release line while
              # still tracking the lock file for anything the server doesn't handle itself (2026.5.1
              # exists beyond the old exact pin).
              version = "~> ${lib.versions.majorMinor authentikVersion}.0";
            };

            variable = {
              AUTHENTIK_MAILGUN_SMTP_PASSWORD.sensitive = true;
              DISCORD_CLIENT_SECRET.sensitive = true;
            };
          }
          [
            (lib.optionalAttrs (protected-hosts != [ ]) {
              resource = {
                authentik_application = lib.listToAttrs (
                  map (vh: {
                    inherit (vh) name;

                    value = {
                      name = vh.label or vh.name;
                      protocol_provider = "\${authentik_provider_proxy.${vh.name}.id}";
                      slug = vh.name;
                    }
                    // lib.optionalAttrs (vh ? icon) { meta_icon = icon-url-of vh; }
                    // lib.optionalAttrs (vh ? group) { inherit (vh) group; }
                    // lib.optionalAttrs (vh.hidden or false) { meta_launch_url = "blank://blank"; };
                  }) protected-hosts
                );

                authentik_outpost.embedded = {
                  # The provider leaves an unset `config` as whatever Authentik has (it's Optional +
                  # Computed, and an update re-sends the value from state), so `authentik_host` -
                  # where the outpost sends browsers to log in - stayed on the old domain after the
                  # move to silverlight.nexus, and every fresh forward-auth login failed with a 400.
                  # Owning it here ties it to `host.domain`. `config` is all-or-nothing (Authentik
                  # stores exactly what's sent), so every key is listed: `OutpostConfig`'s defaults
                  # in authentik/outposts/models.py as of 2026.8.7, `kubernetes_namespace` being what
                  # `get_namespace()` returns outside a pod. Re-check that class on a major upgrade;
                  # a key it adds just takes its default until listed here.
                  config = builtins.toJSON {
                    authentik_host = "https://${url}";
                    authentik_host_browser = "";
                    authentik_host_insecure = false;
                    container_image = null;
                    docker_labels = null;
                    docker_map_ports = true;
                    docker_network = null;
                    kubernetes_disable_x509_strict = false;
                    kubernetes_disabled_components = [ ];
                    kubernetes_httproute_annotations = { };
                    kubernetes_httproute_parent_refs = [ ];
                    kubernetes_image_pull_secrets = [ ];
                    kubernetes_ingress_annotations = { };
                    kubernetes_ingress_class_name = null;
                    kubernetes_ingress_path_type = null;
                    kubernetes_ingress_secret_name = "authentik-outpost-tls";
                    kubernetes_json_patches = null;
                    kubernetes_namespace = "default";
                    kubernetes_replicas = 1;
                    kubernetes_service_type = "ClusterIP";
                    log_level = "info";
                    object_naming_template = "ak-outpost-%(name)s";
                    refresh_interval = "minutes=5";
                  };

                  name = "authentik Embedded Outpost";
                  protocol_providers = map (vh: "\${authentik_provider_proxy.${vh.name}.id}") protected-hosts;
                };

                authentik_policy_binding = lib.listToAttrs (lib.concatMap (vh: binding-entries-for vh.name vh) protected-hosts);

                authentik_provider_proxy = lib.listToAttrs (
                  map (vh: {
                    inherit (vh) name;

                    value = {
                      inherit (vh) name;
                      # Default is `minutes=10` - the outpost re-checks/refreshes against this
                      # cadence, and any friction in that silent refresh reads to a user as
                      # getting logged out constantly. Matches `authentik_stage_user_login`'s
                      # own bump above, capped by whichever expires first.
                      access_token_validity = "days=30";
                      authorization_flow = "\${data.authentik_flow.default-authorization-flow.id}";
                      external_host = "https://${hostname-of vh}";
                      invalidation_flow = "\${data.authentik_flow.default-invalidation-flow.id}";
                      mode = "forward_single";
                    };
                  }) protected-hosts
                );
              };
            })
            (lib.optionalAttrs (oidc-hosts != [ ]) {
              data = {
                # `signing_key`: with none attached, authentik doesn't fall back to a default keypair -
                # it signs id_tokens with the CLIENT SECRET under HS256 ("No Certificate at all,
                # assume HS256", `OAuth2Provider.jwt_key`). Clients that actually verify the id_token
                # expect an asymmetric alg and reject that; Immich, whose default `signingAlgorithm` is
                # RS256, fails the login with "unexpected JWT alg received" and even names this exact
                # cause in its own warning ("...or that you have specified a signing key in your OAuth
                # provider"). This is the keypair authentik generates for itself on first start, and
                # it's RSA (`CertificateBuilder.alg` is `PrivateKeyAlg.RSA`), so `jwt_key` reports
                # RS256 - matching what these clients expect without further configuration.
                #
                # `fetch_certificate`/`fetch_key` OFF because both default ON, and `key_data` would
                # pull authentik's PRIVATE KEY into the state file - which, for harmony, is committed
                # to this public repo (see the header comment on encryption). Only `.id` is needed to
                # reference the keypair, and that's returned regardless.
                authentik_certificate_key_pair.signing = {
                  fetch_certificate = false;
                  fetch_key = false;
                  name = "authentik Self-signed Certificate";
                };

                # `grant_types`, `property_mappings` and `signing_key` below ALL have to be spelled
                # out, for the same underlying reason: authentik's API defaults them to empty and only
                # its own admin UI pre-fills them, so a provider built through the API (like these)
                # comes out inert unless we say so. `authentik_provider_proxy` above is immune and
                # hides the problem - authentik's `ProxyProvider.set_oauth_defaults()` reassigns its
                # own `grant_types`, `property_mappings` AND `signing_key` server-side on every save -
                # which is exactly why forward-auth worked while these OIDC providers didn't.
                #
                # `grant_types`: the model is `ArrayField(..., default=list)` - an EMPTY list, not the
                # obvious `[authorization_code]`. authentik's authorize view rejects any flow whose
                # grant type isn't listed (`if self.grant_type not in self.provider.grant_types`)
                # with a bare `invalid_request`/"The request is otherwise malformed" and no further
                # explanation, which is what a login against these providers actually returned.
                # `refresh_token` isn't needed by anything here today; it's what lets a client ask for
                # `offline_access` later without rediscovering this the hard way.
                #
                # `property_mappings`: an OAuth2 provider returns ONLY the claims whose scope mapping
                # is attached to it - `ScopeMapping.objects.filter(provider=provider,
                # scope_name__in=scopes_from_client)` in authentik's userinfo view - so with none
                # attached, userinfo comes back with no `email`, no `profile`, no `groups`. These are
                # the same three the UI's form pre-selects. `profile` is what carries the `groups`
                # claim - see the default mapping's expression, `[group.name for group in
                # request.user.groups.all()]` - so group-based permissions in a downstream app
                # (storyteller.nix) depend on this too, not just on a `groups` scope being requested.
                # (Requesting a scope authentik doesn't know is harmless, incidentally: it logs and
                # intersects with what's attached rather than erroring.)
                authentik_property_mapping_provider_scope = {
                  oidc-defaults.managed_list = [
                    "goauthentik.io/providers/oauth2/scope-openid"
                    "goauthentik.io/providers/oauth2/scope-email"
                    "goauthentik.io/providers/oauth2/scope-profile"
                  ];

                  # The defaults plus `offline_access`, for `oidc.public` hosts (virtual-host.nix):
                  # without that mapping Authentik issues no refresh token, and a public client has
                  # no server-side session to fall back on.
                  oidc-defaults-with-offline-access.managed_list = [
                    "goauthentik.io/providers/oauth2/scope-openid"
                    "goauthentik.io/providers/oauth2/scope-email"
                    "goauthentik.io/providers/oauth2/scope-profile"
                    "goauthentik.io/providers/oauth2/scope-offline_access"
                  ];

                  # The same set minus `email`, which `email-verified` hosts get from
                  # `authentik_property_mapping_provider_scope.email-verified` below instead.
                  oidc-defaults-without-email.managed_list = [
                    "goauthentik.io/providers/oauth2/scope-openid"
                    "goauthentik.io/providers/oauth2/scope-profile"
                  ];
                };
              };

              resource = {
                authentik_application = lib.listToAttrs (
                  map (vh: {
                    name = "${vh.name}-oidc";

                    value = {
                      name = vh.label or vh.name;
                      protocol_provider = "\${authentik_provider_oauth2.${vh.name}-oidc.id}";
                      slug = vh.name;
                    }
                    // lib.optionalAttrs (vh ? icon) { meta_icon = icon-url-of vh; }
                    // lib.optionalAttrs (vh ? group) { inherit (vh) group; }
                    # Without one, Authentik derives the launch URL from the first redirect URI -
                    # the host-scoped name - so a `global` host needs it set even with no path.
                    // lib.optionalAttrs (vh.oidc ? launch-path || vh.global or false) {
                      meta_launch_url = "https://${launch-hostname-of vh}${vh.oidc.launch-path or ""}";
                    }
                    // lib.optionalAttrs (vh.hidden or false) { meta_launch_url = "blank://blank"; };
                  }) oidc-hosts
                );

                authentik_policy_binding = lib.listToAttrs (lib.concatMap (vh: binding-entries-for "${vh.name}-oidc" vh) oidc-hosts);

                # For `oidc.email-verified` hosts (virtual-host.nix). Authentik's stock `email` mapping
                # hard-codes `"email_verified": False`, and PocketBase (beszel.nix) drops an
                # unverified email entirely, so it can't match an OIDC login to the account
                # Terraform created for that same email; RomM (romm.nix) refuses the login outright
                # ("Email is not verified"). Claiming `True` trusts Authentik's email
                # exactly as much as the account itself already does: it was copied from there.
                authentik_property_mapping_provider_scope =
                  lib.optionalAttrs (lib.any (vh: vh.oidc.email-verified or false) oidc-hosts)
                    {
                      email-verified = {
                        expression = ''
                          return {
                              "email": request.user.email,
                              "email_verified": True,
                          }
                        '';

                        name = "OpenID 'email' (verified)";
                        scope_name = "email";
                      };
                    };

                authentik_provider_oauth2 = lib.listToAttrs (
                  map (vh: {
                    name = "${vh.name}-oidc";

                    value = {
                      inherit (vh) name;
                      # Default is `minutes=10` - same reasoning as `authentik_provider_proxy`'s
                      # own bump above, so a native OIDC app (Immich/Nextcloud/Seerr) doesn't
                      # force a re-login every 10 minutes either. Equal to (not under)
                      # `refresh_token_validity`'s own default of `days=30` - harmless since
                      # nothing here refreshes past the underlying authentik session anyway
                      # (also capped at `days=30` above), but worth knowing if that default
                      # ever changes independently.
                      access_token_validity = "days=30";

                      allowed_redirect_uris = lib.concatMap (
                        hostname:
                        map (path: {
                          matching_mode = "strict";
                          redirect_uri_type = "authorization";
                          url = "https://${hostname}${path}";
                        }) vh.oidc.redirect-paths
                      ) (hostnames-of vh);

                      authorization_flow = "\${data.authentik_flow.default-authorization-flow.id}";
                      client_id = vh.name;

                      grant_types = [
                        "authorization_code"
                        "refresh_token"
                      ];

                      invalidation_flow = "\${data.authentik_flow.default-invalidation-flow.id}";

                      property_mappings =
                        if vh.oidc.public or false then
                          "\${data.authentik_property_mapping_provider_scope.oidc-defaults-with-offline-access.ids}"
                        else if vh.oidc.email-verified or false then
                          "\${concat(data.authentik_property_mapping_provider_scope.oidc-defaults-without-email.ids, [authentik_property_mapping_provider_scope.email-verified.id])}"
                        else
                          "\${data.authentik_property_mapping_provider_scope.oidc-defaults.ids}";

                      signing_key = "\${data.authentik_certificate_key_pair.signing.id}";
                    }
                    // lib.optionalAttrs (vh.oidc ? sub-mode) { sub_mode = vh.oidc.sub-mode; }
                    // (
                      if vh.oidc.public or false then
                        { client_type = "public"; }
                      else
                        { client_secret = "\${var.${tf-var-name-of vh.oidc.client-secret}}"; }
                    );
                  }) oidc-hosts
                );
              };

              variable =
                lib.genAttrs (map (vh: tf-var-name-of vh.oidc.client-secret) (lib.filter (vh: !(vh.oidc.public or false)) oidc-hosts))
                  (_: {
                    sensitive = true;
                  });
            })
            # The bare domain's record, for the redirect vhost in `nixos` above. dns.nix only makes
            # records for `<service>.` and `*.<host>.` names, never the apex. Cloudflare flattens a
            # CNAME at the apex, so `host.dns-record` works here as it does everywhere else.
            (lib.optionalAttrs (global && host ? dns-record) {
              resource.cloudflare_dns_record.current-apex = {
                inherit (host.dns-record) content type;
                name = host.domain;
                proxied = false;
                ttl = 1800;
                zone_id = host.cloudflare-zone-id;
              };
            })
          ];

      # No `port`: authentik-nix's own module wires `services.nginx.virtualHosts.${url}.locations`
      # directly (see `services.authentik.nginx` below), same pattern as Nextcloud's PHP-FPM vhost.
      # This entry only exists so nginx.nix's `serverAliases`/global-toggle and homepage.nix's
      # dashboard tile can pick Authentik up like every other service - `url` MUST be given
      # explicitly (not left to nginx.nix's own `${name}.${host.name}.${domain}` default), or
      # nginx.nix and `services.authentik.nginx.host` below would disagree on Authentik's vhost
      # name and produce two separate, non-merging `virtualHosts` entries instead of one. `global`
      # is still passed through so dns.nix keeps creating the canonical record - see the `url`
      # binding's comment above for why Authentik's `global` means something stronger than every
      # other service's (replace, not merely alias).
      virtual-host = {
        inherit global url;
        group = "Infra";
        homepage.description = "Single sign-on";
        host = host.name;
        icon = "authentik.svg";
        label = "Authentik";
        name = "auth";
      };
    };
}

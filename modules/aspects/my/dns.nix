# DNS-as-code for canonicalized ("global") services, managed via terranix (Nix -> Terraform
# config, see modules/terranix.nix) and the Cloudflare provider. Registration stays at Namecheap -
# only DNS hosting (nameservers) moves to Cloudflare, for its free/no-minimum-spend API access.
#
#   nix run .#harmony-tf.plan   — preview changes
#   nix run .#harmony-tf        — apply
#   nix run .#harmony-tf.destroy
#   nix develop .#harmony-tf    — shell with opentofu
#   nix build .#harmony-tf.config — inspect the generated config.tf.json
#
# The Cloudflare API token is never written into the generated config or into Terraform state -
# the provider reads it from the CLOUDFLARE_API_TOKEN env var, contributed below via
# `settings.terraform = true;` (modules/terranix.nix). Run `agenix rekey -a` once to
# materialize it (from any machine with the YubiKey, same as any other secret).
#
# The `nix run .#harmony-tf*` commands above, by contrast, only work when run ON harmony itself
# (never off-host, e.g. a dev laptop) - they read the already-decrypted `/run/agenix/cloudflare-api-token`
# rather than the raw secret file, and harmony's own ZFS dataset backs Terraform state too (see
# modules/terranix.nix's own comments on both). `harmony-tf-apply.service` also runs `plan`/`apply`
# automatically on every `nixos-rebuild switch` that changes anything Terraform-relevant, so
# applying by hand is normally unnecessary.
#
# One-time setup on Cloudflare's side: add silverlight.nexus as a site (free plan), note its Zone
# ID from the zone's Overview page (set as `host.cloudflare-zone-id` - see modules/den.nix; not a
# secret, just an account-specific identifier, so it's ordinary version-controlled Nix rather than
# a TF_VAR to set by hand), create an API token scoped to `Zone / DNS / Edit` for that zone, and
# switch the domain's nameservers at Namecheap to the ones Cloudflare assigns.
#
# Every DNS record for a host - its own root/apex hostname (`<host>.<domain>` - homepage.nix's
# root landing page lives here, deliberately not under the wildcard, see its own comment), its
# wildcard (`*.<host>.<domain>`), and every canonicalized service's global alias (`<name>.<domain>`)
# - points at the same place: `host.dns-record` (see modules/den.nix), a plain `{ type; content; }`.
# One field on the host definition, applying to every record that host produces; a host with no
# `dns-record` gets no DNS resources at all. This also means no `TF_VAR_<host>_ipv4` to keep
# updated by hand - `content` is ordinary version-controlled Nix, typically a CNAME to the host's
# `dynamic-ipv4-record`: an IPv4-only A record the host keeps current itself (the
# `dynamic-ipv4-record` service below). When that record is the host's root name, as harmony's is,
# it takes the root record's place: Terraform declares no root record then. Not a CNAME to a
# router's own dynamic-DNS name: that carries the router's IPv6 address too, and port forwarding
# only works over IPv4.
#
# Which services get a global alias comes from the `virtual-host` attribute (the same aggregated data
# nginx.nix uses for `serverAliases`) - flip `global = true;` on a service's `virtual-host` entry
# and it picks up a DNS record here automatically, nothing else to touch. This only works because
# modules/terranix.nix shims a `warnings` option into terranix's module type - see its header
# comment for why that's needed for a `terranix` field to consume den context (an attribute, here) at
# all.
#
# `host` is requested at the ASPECT level (`my.dns = { host, ... }: {...};`) - that's the only
# place Den resolves entity-kind context. `virtual-host` is an attribute, which Den only delivers at
# the CLASS level, so it's requested on the `terranix` field itself instead
# (`terranix = { virtual-host, ... }: {...};`); requesting it on the outer aspect wrapper alongside
# `host` silently makes the whole aspect (including `secrets`!) inert - Den only recognizes
# host/user/home as aspect-level parametric args, so an unrecognized name there isn't an error, the
# aspect just never gets invoked at all.
#
# `nix flake check` also fails if two DIFFERENT hosts both flag a service `global = true;` under
# the same alias - each host's Terraform config (modules/terranix.nix) is a separate,
# non-interacting apply/state, so nothing else would catch two hosts creating competing Cloudflare
# records for the same hostname. That check reads every host's own resolved
# `services.nginx.virtualHosts` straight out of `config.flake.nixosConfigurations` from `perSystem`
# below - safe ONLY because it references the file's own top-level `config` (closed over, not
# re-requested). Re-requesting `config` in `perSystem`'s own arg list shadows it with a different,
# per-system-scoped `config` that closes a real cycle on `.flake.nixosConfigurations` ("infinite
# recursion encountered") - this bit us once already; don't add `config` to the perSystem function
# signature below.
let
  # The `dynamic-ipv4-record` service's script (see below), shared with its check in `perSystem`.
  # `curl` is a parameter so the check can swap in a fake one.
  dynamic-ipv4-record =
    {
      pkgs,
      name,
      zone,
      curl ? pkgs.curl,
    }:
    pkgs.writeShellApplication {
      name = "dynamic-ipv4-record";

      runtimeInputs = [
        curl
        pkgs.jq
      ];

      text = ''
        name=${pkgs.lib.escapeShellArg name}
        api=https://api.cloudflare.com/client/v4/zones/${zone}/dns_records

        ip=$(curl -4fsS --max-time 10 https://api.ipify.org ||
          curl -4fsS --max-time 10 https://ipv4.icanhazip.com)
        if ! [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
          echo "Not an IPv4 address: $ip" >&2
          exit 1
        fi

        # The token goes in through a file descriptor, never on curl's command line, where
        # any local user could read it.
        cloudflare() {
          local response
          response=$(curl -sS --fail-with-body --max-time 30 \
            -H @<(printf 'Authorization: Bearer %s\n' "$(< "$CREDENTIALS_DIRECTORY/token")") \
            -H 'Content-Type: application/json' "$@") || {
            echo "Cloudflare API: $response" >&2
            return 1
          }
          printf '%s' "$response"
        }

        records=$(cloudflare --get --data-urlencode "name=$name" "$api")
        record=$(jq -c '[.result[] | select(.type == "A" or .type == "CNAME")][0] // empty' <<<"$records")
        if [ "$(jq -r '"\(.type) \(.content)"' <<<"$record")" = "A $ip" ]; then
          exit 0
        fi

        body=$(jq -n --arg ip "$ip" --arg name "$name" \
          '{content: $ip, name: $name, proxied: false, ttl: 300, type: "A"}')
        if [ -n "$record" ]; then
          cloudflare -X PATCH -d "$body" "$api/$(jq -r .id <<<"$record")" >/dev/null
        else
          cloudflare -X POST -d "$body" "$api" >/dev/null
        fi
        echo "Pointed $name at $ip (was: ''${record:+$(jq -r '"\(.type) \(.content)"' <<<"$record")})"
      '';
    };
in
{ config, self, ... }: {
  my.dns = { host, ... }: {
    # A legacy domain (see modules/den.nix) that's been left to expire has to be retired while it
    # still resolves - otherwise its redirect vhosts' ACME renewals fail every run, and Terraform
    # can no longer delete its records out of a zone that's gone. `self.lastModified` (the flake's
    # last commit time) stands in for "now", since pure evaluation has no clock; with Renovate
    # committing near-daily it lags the real date by a day or two at most.
    nixos =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        # Waits (up to 5 minutes, then lets lego try anyway) until each "<zone> <name>" pair it's
        # given resolves at the zone's own nameservers. Asked directly, without recursion: a
        # caching resolver would hold on to the "no such name" answer for the zone's negative TTL
        # (30 minutes on Cloudflare), long after the record appears. `dig +short` prints its
        # errors on stdout behind `;;`, hence the `grep -v`.
        wait-for-dns = pkgs.writeShellScript "acme-wait-for-dns" ''
          set -u
          deadline=$((SECONDS + 300))
          while [ $# -gt 0 ]; do
            zone=$1 name=$2
            shift 2
            until
              ns=$(${pkgs.dnsutils}/bin/dig +short NS "$zone" | grep -v '^;' | head -n1)
              [ -n "$ns" ] && ${pkgs.dnsutils}/bin/dig +norecurse +short "@$ns" "$name" A | grep -qv '^;'
            do
              if [ "$SECONDS" -ge "$deadline" ]; then
                echo "$name still doesn't resolve at $zone's nameservers - ordering anyway" >&2
                exit 0
              fi
              echo "Waiting for $name to resolve at $zone's nameservers..."
              sleep 5
            done
          done
        '';
        zoneOf = name: lib.findFirst (zone: name == zone || lib.hasSuffix ".${zone}" name) null zones;
        zones = [ host.domain ] ++ lib.optional (host ? legacy-domain) host.legacy-domain.name;
      in
      {
        # A switch that adds a hostname outside the `*.<host>` wildcard (a new `global` alias, the
        # apex) introduces its vhost - and so its ACME cert - in the same switch as the Terraform
        # change that creates its DNS record. The cert's HTTP-01 order runs at once, while
        # `<host>-tf-apply` is still planning, so Let's Encrypt finds no record, the oneshot
        # order unit fails, and with it the whole switch (and nh withholds the boot entry).
        # Confirmed live on 2026-12-13: the apex's order failed at 04:28:03, its record was created
        # at 04:28:34.
        #
        # An `after` on `<host>-tf-apply` can't fix this. That unit is `Type = "exec"` on purpose
        # (modules/terranix.nix), so `after` only waits for it to start, and switch-to-configuration
        # queues units one at a time - a new cert's `acme-*` unit can start before tf-apply's job
        # even exists. So each order waits for the thing HTTP-01 actually needs, its names
        # resolving. On a renewal they already do, and this costs two DNS queries.
        systemd.services = lib.mkMerge [
          (lib.mapAttrs' (
            cert: certConfig:
            lib.nameValuePair "acme-order-renew-${cert}" {
              serviceConfig.ExecStartPre = [
                (lib.escapeShellArgs (
                  [ wait-for-dns ]
                  ++ lib.concatMap (
                    name:
                    lib.optionals (zoneOf name != null) [
                      (zoneOf name)
                      name
                    ]
                  ) ([ certConfig.domain ] ++ certConfig.extraDomainNames)
                ))
              ];
            }
          ) (lib.filterAttrs (_: certConfig: certConfig.dnsProvider == null) config.security.acme.certs))

          (lib.mkIf (host ? dynamic-ipv4-record) {
            # Keeps `host.dynamic-ipv4-record` (see modules/den.nix) an A record for this host's
            # public IPv4, every 5 minutes. IPv4 only: the router forwards ports for IPv4 alone, so
            # an AAAA record would lead to an address that doesn't serve HTTPS.
            #
            # Edits whichever A or CNAME record holds the name in place, `type` included, or creates
            # one. That's how harmony's root CNAME (Terraform's before this, see `removed` below)
            # became this A record on its own, with no gap. Not cloudflare-dyndns: it can't change a
            # record's type, and it finds the zone by listing every zone, while this uses
            # `host.cloudflare-zone-id`, so Terraform's `Zone / DNS / Edit` token is enough.
            dynamic-ipv4-record = {
              description = "Point ${host.dynamic-ipv4-record} at this host's public IPv4";
              after = [ "network-online.target" ];

              serviceConfig = {
                DynamicUser = true;
                LoadCredential = [ "token:${config.age.secrets.cloudflare-api-token.path}" ];
                Type = "oneshot";
              };

              serviceConfig.ExecStart = lib.getExe (dynamic-ipv4-record {
                inherit pkgs;
                name = host.dynamic-ipv4-record;
                zone = host.cloudflare-zone-id;
              });

              startAt = "*:0/5";
              wants = [ "network-online.target" ];
            };
          })
        ];

        warnings = lib.optional (host ? legacy-domain && self.lastModified >= host.legacy-domain.warn-from) ''
          ${host.legacy-domain.name} is not set to auto-renew and is due to lapse soon. Retire it first:
            1. Delete `legacy-domain` from ${host.name} in modules/den.nix.
            2. `nixos-rebuild switch` ${host.name} (nginx drops its redirect vhosts).
            3. On ${host.name}, `sudo nix run .#${host.name}-tf` and approve the destroys - the old domain's
               DNS records. ${host.name}-tf-apply.service won't do this itself: it refuses any plan that
               deletes something. Do it while the old zone still exists.
            4. Remove ${host.name}'s old certs: `sudo rm -r /var/lib/acme/*.${host.legacy-domain.name}`.
            5. Delete the ${host.legacy-domain.name} site in the Cloudflare dashboard.
        '';
      };

    secrets.cloudflare-api-token = {
      rekeyFile = ../../../secrets/cloudflare-api-token.age;
      settings.terraform = true;
    };

    terranix =
      { lib, virtual-host, ... }:
      let
        # The updater owns the root name as an A record (see modules/den.nix), so Terraform mustn't
        # declare a CNAME there too: a name can't be both.
        dynamicRoot = (host.dynamic-ipv4-record or null) == "${host.name}.${host.domain}";
        globalHosts = lib.filter (vh: vh.global or false) virtual-host;
        legacyRecords = lib.optionalAttrs (host ? legacy-domain) (recordsFor {
          domain = host.legacy-domain.name;
          prefix = "legacy-";
          withRoot = true;
          zone = host.legacy-domain.cloudflare-zone-id;
        });
        # Every record below, for one domain in one Cloudflare zone, with each resource key
        # prefixed by `prefix`. Called once for `host.domain` (prefix "current-"), and once more
        # (prefix "legacy-") for `host.legacy-domain` if the host has one - a domain the host used
        # to live at, still resolved (into its old zone) so nginx.nix's redirect vhosts for it stay
        # reachable.
        recordsFor =
          {
            domain,
            prefix,
            withRoot,
            zone,
          }:
          lib.listToAttrs (
            map (vh: {
              name = "${prefix}${vh.name}";

              value = {
                inherit (host.dns-record) content type;
                name = "${vh.name}.${domain}";
                # DNS-only (not proxied through Cloudflare's edge). This one-level name is
                # actually covered by Cloudflare's free Universal SSL cert, but the per-host
                # wildcard below (`*.${host.name}.${domain}`) is namespaced two levels deep,
                # which that cert doesn't cover (it only spans the apex and one level of
                # wildcard) - proxying it without Cloudflare's paid Advanced Certificate Manager
                # add-on breaks TLS at the edge before nginx is ever reached. Kept DNS-only here
                # too for consistency, since real client traffic now arrives directly (nginx.nix's
                # port-forward rules no longer restrict to Cloudflare's IPs) and nginx already
                # terminates with its own per-host ACME cert.
                proxied = false;
                ttl = 1800;
                zone_id = zone;
              };
            }) globalHosts
          )
          # The host's own root/apex hostname - NOT covered by the wildcard below (a wildcard only
          # matches names with something before it, never its own apex), and homepage.nix's
          # `url = "${host.name}.${domain}"` deliberately doesn't go through the `global`/
          # `globalHosts` path above either (that would produce `homepage.${domain}`, not this).
          // lib.optionalAttrs withRoot {
            "${prefix}${host.name}-root" = {
              inherit (host.dns-record) content type;
              name = "${host.name}.${domain}";
              proxied = false;
              ttl = 1800;
              zone_id = zone;
            };
          }
          // {
            "${prefix}${host.name}-wildcard" = {
              inherit (host.dns-record) content type;
              name = "*.${host.name}.${domain}";
              proxied = false;
              ttl = 1800;
              zone_id = zone;
            };
          };
      in
      lib.optionalAttrs (host ? dns-record) {
        # `host.domain`'s records are prefixed "current-" (here and in minecraft-servers.nix)
        # because the old domain's records were renamed in state from the un-prefixed keys to
        # "legacy-" by one-off `moved` blocks during the move to silverlight.nexus, and OpenTofu
        # rejects a `moved` whose `from` is still declared. Dropping the prefix now would take
        # another round of `moved` blocks.
        # Credentials aren't set here - the provider reads api_token from CLOUDFLARE_API_TOKEN, so
        # nothing sensitive lands in this config or in Terraform state.
        provider.cloudflare = { };

        # Forget, don't delete, the root CNAME Terraform declared before `dynamic-ipv4-record` (the
        # service above) took that name over: that service turns this same record into its A record
        # in place, so deleting it would delete the A record. Either order works: until the service
        # converts it, the CNAMEs pointing here lead on through the old CNAME, as before. Remove
        # this block once it's been applied; after that it matches nothing in state.
        removed = lib.optional dynamicRoot {
          from = "cloudflare_dns_record.current-${host.name}-root";
          lifecycle.destroy = false;
        };

        # Unlike Namecheap's setHosts (which replaces the entire zone in one call), each record
        # here is its own independent resource - Terraform only ever touches what's declared
        # below, so there's no OVERWRITE-style footgun for the rest of the zone.
        resource.cloudflare_dns_record =
          recordsFor {
            inherit (host) domain;
            prefix = "current-";
            withRoot = !dynamicRoot;
            zone = host.cloudflare-zone-id;
          }
          // legacyRecords;

        terraform.required_providers.cloudflare.source = "cloudflare/cloudflare";
      };
  };

  perSystem =
    { lib, pkgs, ... }:
    let
      allEntries = lib.concatLists (
        lib.mapAttrsToList (host: hostnames: map (hostname: { inherit host hostname; }) hostnames) hostnamesByHost
      );
      # Group by hostname; anything claimed by more than one DISTINCT host is a collision.
      collisions = lib.filterAttrs (_: entries: lib.length (lib.unique (map (e: e.host) entries)) > 1) (
        lib.groupBy (e: e.hostname) allEntries
      );
      # `hostnamesByHost`: every hostname each host's nginx vhosts actually claim - both
      # `serverAliases` AND each vhost's own PRIMARY name (the attribute key). The primary name
      # matters too, not just aliases: a service's `url` override can already equal the canonical
      # global name (e.g. authentik.nix/storyteller.nix when `global = true;`), and nginx.nix then
      # deliberately skips adding a redundant alias for it (see its own comment) - so that hostname
      # would otherwise never appear in `serverAliases` at all and slip past this check entirely.
      # Including every host-scoped primary name too (`${vh.name}.${host.name}.${domain}`) is
      # harmless: `host.name` differs per host by construction, so those can never collide across
      # hosts and only the genuinely global-scoped names below ever populate `collisions`.
      hostnamesByHost = lib.mapAttrs (
        _: hostCfg:
        lib.subtractLists reservedHostnames (
          lib.concatLists (
            lib.mapAttrsToList (name: vh: [ name ] ++ (vh.serverAliases or [ ])) (hostCfg.config.services.nginx.virtualHosts or { })
          )
        )
      ) config.flake.nixosConfigurations;
      # `services.nginx.virtualHosts` itself defaults to `{ localhost = { }; }` in nixpkgs
      # (nixos/modules/services/web-servers/nginx/default.nix) regardless of whether nginx is even
      # enabled - not a real public hostname (it never flows through the `virtual-host` attribute /
      # `globalHosts` that actually drives Cloudflare records above), so every host ends up
      # "claiming" it and falsely collides with any other host that merely imports the nginx
      # module. Dropped from `hostnamesByHost` above before comparing.
      reservedHostnames = [ "localhost" ];
    in
    {
      checks = {
        dns-global-uniqueness =
          if collisions == { } then
            pkgs.runCommand "dns-global-uniqueness-check" { } "touch $out"
          else
            throw ''
              Two or more hosts serve the same public hostname - most likely two DIFFERENT hosts
              both flag `global = true;` on a same-named service, which would create competing
              Cloudflare DNS records for it:
              ${lib.concatStringsSep "\n" (
                lib.mapAttrsToList (
                  hostname: entries: "  ${hostname}: ${lib.concatStringsSep ", " (lib.unique (map (e: e.host) entries))}"
                ) collisions
              )}
              Rename one of the services, or drop `global` from all but one host.
            '';

        # Runs the `dynamic-ipv4-record` script against a fake `curl` standing in for the IP lookups
        # and Cloudflare's API, so a change that makes it write the wrong record fails here instead
        # of on every public name.
        dynamic-ipv4-record =
          let
            # Logs each call to $LOG ("<method> <url> auth=<yes|no>"), saves a write's body to $BODY,
            # and answers a dns_records listing with $STATE. $IPIFY_DOWN and $CF_ERROR fail those.
            fake-curl = pkgs.writeShellScriptBin "curl" ''
              method=GET url= auth=no
              while [ $# -gt 0 ]; do
                case $1 in
                  -X) method=$2; shift ;;
                  -d) printf '%s' "$2" > "$BODY"; shift ;;
                  -H) if [[ $2 == @* ]] && grep -qx 'Authorization: Bearer test-token' "''${2#@}"; then auth=yes; fi; shift ;;
                  --data-urlencode | --max-time) shift ;;
                  http*) url=$1 ;;
                esac
                shift
              done
              echo "$method $url auth=$auth" >> "$LOG"
              case $url in
                https://api.ipify.org) [ -z "''${IPIFY_DOWN:-}" ] || exit 7; echo 192.0.2.10 ;;
                https://ipv4.icanhazip.com) echo 192.0.2.10 ;;
                *) if [ -n "''${CF_ERROR:-}" ]; then echo '{"success":false}'; exit 22; fi
                   if [ "$method" = GET ]; then cat "$STATE"; else echo '{"success":true}'; fi ;;
              esac
            '';
            updater = dynamic-ipv4-record {
              inherit pkgs;
              curl = fake-curl;
              name = "home.example.org";
              zone = "zone1";
            };
          in
          pkgs.runCommand "dynamic-ipv4-record-check" { nativeBuildInputs = [ pkgs.jq ]; } ''
            api=https://api.cloudflare.com/client/v4/zones/zone1/dns_records
            export BODY=$PWD/body CREDENTIALS_DIRECTORY=$PWD LOG=$PWD/log STATE=$PWD/state
            echo test-token > token

            # run <case> <expected exit> <records at the name> [env...]
            run() {
              local case=$1 expected=$2
              echo "{\"result\": $3}" > state
              shift 3
              : > log
              rm -f body
              rc=0
              env "$@" ${lib.getExe updater} > out 2>&1 || rc=$?
              if [ "$rc" != "$expected" ]; then
                echo "$case: exited $rc, expected $expected"; cat out log; exit 1
              fi
              if grep -q 'auth=no' <(grep "^[A-Z]* $api" log); then
                echo "$case: a Cloudflare call went without the token"; cat log; exit 1
              fi
            }
            fail() { echo "$1"; cat out log; exit 1; }
            writes() { grep -cE '^(PATCH|POST) ' log || true; }
            wrote-a() { jq -e '.type == "A" and .content == "192.0.2.10" and .name == "home.example.org" and .proxied == false' body > /dev/null; }

            run "CNAME" 0 '[{"id": "r1", "type": "CNAME", "content": "router.example.net"}]'
            grep -qx "PATCH $api/r1 auth=yes" log && wrote-a || fail "CNAME: not PATCHed into the A record"

            run "already right" 0 '[{"id": "r1", "type": "A", "content": "192.0.2.10"}]'
            [ "$(writes)" = 0 ] || fail "already right: wrote anyway"

            run "IP changed" 0 '[{"id": "r1", "type": "A", "content": "198.51.100.1"}]'
            grep -qx "PATCH $api/r1 auth=yes" log && wrote-a || fail "IP changed: not PATCHed"

            run "missing" 0 '[{"id": "t1", "type": "TXT", "content": "unrelated"}]'
            grep -qx "POST $api auth=yes" log && wrote-a || fail "missing: not created"

            run "ipify down" 0 '[{"id": "r1", "type": "A", "content": "192.0.2.10"}]' IPIFY_DOWN=1
            grep -q 'icanhazip' log || fail "ipify down: no fallback"

            run "Cloudflare error" 1 '[]' CF_ERROR=1
            [ "$(writes)" = 0 ] || fail "Cloudflare error: wrote anyway"

            touch $out
          '';
      };
    };
}

{
  my.nginx = {
    nixos =
      {
        config,
        lib,
        pkgs,
        utils,
        host,
        virtual-host,
        ...
      }:
      let
        inherit (host) domain;
        # Address of Authentik's embedded outpost, used to gate `protected` virtual hosts behind
        # forward-auth. Matches the address authentik-nix's own nginx integration proxies to.
        authentikOutpost = "https://127.0.0.1:9443";
        # nginx only inherits a parent context's `add_header` directives into a location that
        # doesn't declare any of its own. Forward-auth locations below need `add_header
        # Set-Cookie` to propagate Authentik's session cookie, which would otherwise silently
        # drop the site-wide security headers from `appendHttpConfig` for those locations.
        securityHeaders = ''
          add_header Strict-Transport-Security $hsts_header;
          add_header 'Referrer-Policy' 'origin-when-cross-origin';
          add_header X-Frame-Options DENY;
          add_header X-Content-Type-Options nosniff;
        '';
      in
      {
        # Open firewall ports for HTTP and HTTPS
        networking.firewall.allowedTCPPorts = [
          80
          443
        ];

        security.acme = {
          acceptTerms = true;
          defaults.email = "letsencrypt@alias.oscarmarshall.com";
        };

        services.nginx = {
          enable = true;

          appendHttpConfig = ''
            # Add HSTS header with preloading to HTTPS requests.
            # Adding this header to HTTP requests is discouraged
            map $scheme $hsts_header {
              https   "max-age=31536000; includeSubdomains; preload";
            }
            add_header Strict-Transport-Security $hsts_header;

            # Enable CSP for your services.
            #add_header Content-Security-Policy "script-src 'self'; object-src 'none'; base-uri 'none';" always;

            # Minimize information leaked to other domains
            add_header 'Referrer-Policy' 'origin-when-cross-origin';

            # Disable embedding as a frame
            add_header X-Frame-Options DENY;

            # Prevent injection of code in other mime types (XSS Attacks)
            add_header X-Content-Type-Options nosniff;

            # This might create errors
            proxy_cookie_path / "/; secure; HttpOnly; SameSite=strict";
          '';

          recommendedBrotliSettings = true;
          recommendedGzipSettings = true;
          recommendedOptimisation = true;
          recommendedProxySettings = true;
          recommendedTlsSettings = true;
          # nginx's default bucket size can't fit our longest server_name once enough
          # <service>.<host>.<domain> vhosts pile up (e.g. bookshelf-audiobooks.harmony.…, 47
          # chars) - it then refuses to start at all ("could not build server_names_hash, you
          # should increase server_names_hash_bucket_size"). 128 leaves headroom for future
          # services without revisiting this.
          serverNamesHashBucketSize = 128;

          virtualHosts =
            lib.listToAttrs (
              map (
                vh:
                let
                  global-url = "${vh.name}.${domain}";
                  # Every service is namespaced under its host by default (immich.harmony.…), so
                  # multiple hosts can run the same service without colliding on one wildcard DNS
                  # entry. A service opts into also being reachable at the bare, host-agnostic name
                  # (immich.…) via `global = true;` on its `virtual-host` record — surfaced as an
                  # nginx `serverAlias`, which nixos's ACME integration automatically adds as a SAN
                  # on the same certificate.
                  url = vh.url or "${vh.name}.${host.name}.${domain}";
                in
                lib.nameValuePair url (
                  {
                    enableACME = true;

                    # appendHttpConfig's proxy_cookie_path rewrite appends its own secure/HttpOnly/
                    # SameSite flags to every Set-Cookie header, even ones a backend already set its
                    # own correct flags on. That produces a Set-Cookie with duplicated attributes,
                    # which browsers can silently refuse to store — breaking login for any backend
                    # that manages its own cookie security (e.g. Immich). Opt out per host via
                    # `preserveCookieFlags = true;` on the `virtual-host` record.
                    extraConfig =
                      lib.optionalString (vh.preserveCookieFlags or false) ''
                        proxy_cookie_path / /;
                      ''
                      # Server-level so it covers every location (incl. a `port`-less vhost's own).
                      # Without it nginx's 10m default (services.nginx.clientMaxBodySize) 413s any
                      # larger request before the backend ever sees it.
                      + lib.optionalString (vh ? maxBodySize) ''
                        client_max_body_size ${vh.maxBodySize};
                      '';

                    forceSSL = true;
                    # Skips adding `global-url` when a service's own `url` override (e.g.
                    # authentik.nix's, when `global`) already IS the canonical name - the usual case
                    # is `url` staying host-scoped, with `global-url` merely an alias alongside it.
                    serverAliases = lib.optionals (vh.global or false && url != global-url) [ global-url ];
                  }
                  # A `protected` vhost with no `port` (e.g. docs.nix's static site, served off its own
                  # `root`) still gets the `"/"` location - just without a proxyPass - so the
                  # forward-auth config below has somewhere to attach.
                  // lib.optionalAttrs (vh ? port || vh.protected or false) {
                    locations = {
                      "/" = {
                        extraConfig =
                          # Overrides recommendedProxySettings' 60s proxy_{connect,send,read}_timeout
                          # trio for a backend whose own request handling can legitimately outlast
                          # that - e.g. Bookshelf's search, which calls out to an external metadata
                          # provider synchronously (see bookshelf.nix's own `proxyTimeout`). Without
                          # this, nginx cuts the connection and returns its OWN 504 before the backend
                          # ever gets a chance to finish and reply.
                          lib.optionalString (vh ? proxyTimeout) ''
                            proxy_connect_timeout ${toString vh.proxyTimeout}s;
                            proxy_send_timeout ${toString vh.proxyTimeout}s;
                            proxy_read_timeout ${toString vh.proxyTimeout}s;
                          ''
                          + lib.optionalString (vh.protected or false) ''
                            auth_request /outpost.goauthentik.io/auth/nginx;
                            error_page 401 = @goauthentik_proxy_signin;

                            auth_request_set $auth_cookie $upstream_http_set_cookie;
                            add_header Set-Cookie $auth_cookie;
                            ${securityHeaders}

                            auth_request_set $authentik_username $upstream_http_x_authentik_username;
                            auth_request_set $authentik_groups $upstream_http_x_authentik_groups;
                            auth_request_set $authentik_email $upstream_http_x_authentik_email;
                            auth_request_set $authentik_name $upstream_http_x_authentik_name;
                            auth_request_set $authentik_uid $upstream_http_x_authentik_uid;
                          ''
                          # Only where there's a backend to pass them to: a `proxy_set_header` here
                          # replaces every inherited one, which recommendedProxySettings re-adds only
                          # for a location with proxyPass - so on a static `protected` site (docs.nix)
                          # these would be dead config gixy rejects (proxy_set_header_redefinition).
                          + lib.optionalString (vh.protected or false && vh ? port) ''
                            proxy_set_header X-authentik-username $authentik_username;
                            proxy_set_header X-authentik-groups $authentik_groups;
                            proxy_set_header X-authentik-email $authentik_email;
                            proxy_set_header X-authentik-name $authentik_name;
                            proxy_set_header X-authentik-uid $authentik_uid;
                          ''
                          # A service names an age secret (an htpasswd-format file) via
                          # `basicAuthSecret` to gate its vhost on a static credential instead of
                          # Authentik - for backends with no browser session to carry a forward-auth
                          # cookie (e.g. Netdata's REST API, called by scripts, not humans). Mutually
                          # exclusive with `protected` in practice, like `oidc` (see virtual-host.nix).
                          + lib.optionalString (vh ? basicAuthSecret) ''
                            auth_basic "API access";
                            auth_basic_user_file ${config.age.secrets.${vh.basicAuthSecret}.path};
                          '';

                        # No trailing URI here (deliberately, like the regex bypassAuthPaths
                        # locations below): with one, nginx has to decode+re-merge the request URI to
                        # splice it onto the backend path, and an encoded slash anywhere in it (e.g.
                        # Collabora's WOPI websocket path, which embeds a full url-encoded WOPISrc
                        # URL) trips that merge and nginx 400s the request before it ever reaches the
                        # backend - confirmed by bisecting: `/foo%2Fbar` 400s, `/foo` doesn't, on this
                        # exact location. Omitting the URI makes nginx forward $request_uri verbatim,
                        # which every location here is "/" (matches the whole path) so this is a
                        # no-op for every other backend already relying on the old behavior.
                        proxyPass = lib.mkIf (vh ? port) "http://${vh.upstreamHost or "127.0.0.1"}:${toString vh.port}";
                        # recommendedProxySettings clears the Connection header (`proxy_set_header
                        # Connection "";`), which breaks WebSocket upgrades. Backends that use them
                        # (e.g. Immich's real-time updates) opt in via `websockets = true;` on their
                        # `virtual-host` record — nginx's standard websocket idiom (see
                        # https://nginx.org/en/docs/http/websocket.html), which sends `Connection:
                        # close` instead of keep-alive for non-Upgrade requests on that host. Fine
                        # here: upstream is always loopback or another local namespace, so the lost
                        # keep-alive just costs an extra local handshake, not a real round trip.
                        proxyWebsockets = vh.websockets or false;
                      };
                    }
                    // lib.optionalAttrs (vh.protected or false) (
                      lib.listToAttrs (
                        map (
                          path:
                          lib.nameValuePair "~ ${path}" {
                            # `proxyTimeout` needs repeating here (not just the `"/"` location above) -
                            # a bypassAuthPath is a SEPARATE location block, matched instead of `"/"`
                            # for any request under it (e.g. Bookshelf's own `/api/v1/search`, the
                            # actual endpoint `proxyTimeout` exists to cover), and nginx locations
                            # don't inherit each other's directives.
                            #
                            # The identity headers are blanked (an empty value makes nginx drop the
                            # header) since nothing here overwrites them the way `"/"`'s
                            # auth_request_set does - otherwise a client could send its own
                            # `X-authentik-username` straight through to a backend that trusts it
                            # (Paperless, Headplane), skipping Authentik entirely.
                            extraConfig = ''
                              proxy_set_header X-authentik-username "";
                              proxy_set_header X-authentik-groups "";
                              proxy_set_header X-authentik-email "";
                              proxy_set_header X-authentik-name "";
                              proxy_set_header X-authentik-uid "";
                            ''
                            + lib.optionalString (vh ? proxyTimeout) ''
                              proxy_connect_timeout ${toString vh.proxyTimeout}s;
                              proxy_send_timeout ${toString vh.proxyTimeout}s;
                              proxy_read_timeout ${toString vh.proxyTimeout}s;
                            '';

                            # No URI on proxyPass: regex locations can't auto-rewrite the matched path, so this
                            # forwards the original path+query untouched, without the auth_request config below.
                            proxyPass = "http://${vh.upstreamHost or "127.0.0.1"}:${toString vh.port}";
                          }
                        ) (vh.bypassAuthPaths or [ ])
                      )
                    )
                    // lib.optionalAttrs (vh.protected or false) {
                      "/outpost.goauthentik.io" = {
                        extraConfig = ''
                          # No explicit `proxy_set_header Host` here: recommendedProxySettings
                          # already adds one (any location with proxyPass gets it) and nginx doesn't
                          # deduplicate repeated proxy_set_header lines for the same name — an
                          # explicit second one here sent the upstream a request with two literal
                          # `Host:` header lines. Go's net/http (Authentik's outpost server) rejects
                          # that outright with a bare 400 before any application code runs, which is
                          # why it never showed up in Authentik's own logs, even at trace level.
                          proxy_set_header X-Original-URL $scheme://$http_host$request_uri;
                          add_header Set-Cookie $auth_cookie;
                          ${securityHeaders}
                          auth_request_set $auth_cookie $upstream_http_set_cookie;
                          proxy_pass_request_body off;
                          proxy_set_header Content-Length "";
                        '';

                        proxyPass = "${authentikOutpost}/outpost.goauthentik.io";
                      };

                      "@goauthentik_proxy_signin".extraConfig = ''
                        internal;
                        add_header Set-Cookie $auth_cookie;
                        ${securityHeaders}
                        # Authentik's own forward-auth (single application) docs redirect back to
                        # the CURRENT app's own domain, not Authentik's - every protected vhost
                        # already has its own "/outpost.goauthentik.io" location (below) proxying
                        # to the same embedded outpost, so $http_host lands back on a domain the
                        # outpost can actually match to this provider. Redirecting to Authentik's
                        # own domain instead landed on "Not Found", since that domain has no
                        # per-provider Host-header context for the outpost to key off of.
                        return 302 "https://$http_host/outpost.goauthentik.io/start?rd=$scheme://$http_host$request_uri";
                      '';
                    };
                  }
                )
              ) virtual-host
            )
            # A domain this host used to live at (`host.legacy-domain`, see modules/den.nix): every
            # hostname above (primary and global alias alike) gets a twin under the old domain that
            # only redirects to it, path and query intact. 308 rather than 301 so non-GET requests
            # (OIDC callbacks, *arr API clients) keep their method and body. Tailscale clients are
            # the exception: their control connection is an HTTP upgrade that never follows
            # redirects, so a node on the old Headscale URL stays offline until it re-logs in with
            # `tailscale up --login-server=<new URL> --force-reauth`. Each twin is named exactly what the vhost was called before the move, so it
            # reuses its ACME cert directory in /var/lib/acme. A twin whose old cert also covered a
            # `global` alias as a SAN is reissued (it no longer carries that alias), and each alias
            # gets a twin - and cert - of its own: 2 new certs per service with a separate global
            # alias, none for the rest.
            // lib.optionalAttrs (host ? legacy-domain) (
              lib.listToAttrs (
                lib.concatMap (
                  vh:
                  let
                    global-url = "${vh.name}.${domain}";
                    url = vh.url or "${vh.name}.${host.name}.${domain}";
                  in
                  map (
                    hostname:
                    lib.nameValuePair "${lib.removeSuffix domain hostname}${host.legacy-domain.name}" {
                      enableACME = true;
                      forceSSL = true;
                      globalRedirect = hostname;
                      redirectCode = 308;
                    }
                  ) (lib.unique ([ url ] ++ lib.optional (vh.global or false) global-url))
                ) virtual-host
              )
            );
        };

        # lego gives up on the first error from Let's Encrypt other than a bad nonce. A one-off
        # error then fails the order unit, and with it a whole `nixos-rebuild switch`. systemd's
        # own `Restart=` (every 15 minutes) comes too late to save the switch. Confirmed live on
        # 2026-12-19: the ec256 -> ec384 key-type change reissued every cert, and profilarr's
        # order passed validation, then got `404 Certificate not found` when it downloaded the
        # cert. The same order went through at the 15-minute retry.
        #
        # So each order gets up to 3 attempts, 30s then 60s apart, but only after the script's
        # fatal exits: 10 (a full order failed) and 11 (a renewal that's due failed). A failed
        # renewal that isn't due yet exits 0, so an offline switch isn't slowed down. The
        # nixpkgs script runs unchanged, rebuilt exactly as nixpkgs builds its `ExecStart`,
        # and it takes its `maxConcurrentRenewals` lock again on each attempt. A retry is a
        # new order. Let's Encrypt allows 5 duplicate certificates per week, so 3 attempts
        # still leave headroom.
        systemd.services = lib.mapAttrs' (
          cert: _:
          let
            retry = pkgs.writeShellScript "acme-order-retry" ''
              for delay in 30 60 ""; do
                "$@" && exit 0
                status=$?
                case $status in
                  10 | 11) ;;
                  *) exit "$status" ;;
                esac
                [ -n "$delay" ] || break
                echo "acme order failed (exit $status), retrying in ''${delay}s" >&2
                sleep "$delay"
              done
              exit "$status"
            '';
            service = config.systemd.services.${unit};
            start = utils.systemdUtils.lib.makeJobScript {
              inherit (service) enableStrictShellChecks;
              name = "${unit}-start";
              text = service.script;
            };
            unit = "acme-order-renew-${cert}";
          in
          lib.nameValuePair unit { serviceConfig.ExecStart = lib.mkForce "${retry} ${start}"; }
        ) config.security.acme.certs;
      };

    port-forward = [
      {
        name = "http";
        port = 80;
      }
      {
        name = "https";
        port = 443;
      }
    ];
  };
}

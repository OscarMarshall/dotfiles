{ lib, inputs, ... }:
let
  namespace = "proton0";
  # Pinned explicitly (rather than left at VPN-Confinement's own default) so this value can be
  # referenced here for the `virtual-host` upstream, without needing `config` in a scope that
  # doesn't have it.
  namespaceAddress = "192.168.15.1";
  # The version MyAnonamouse's client whitelist is known to accept - checked against the pinned
  # package below, and compared with the main nixpkgs input's own qbittorrent-nox to warn when that
  # has moved on (`workarounds.qbittorrent-pin`), so a bump here is a deliberate decision once MAM
  # allows it.
  pinnedVersion = "5.3.1";
  port = 8080;
  # ProtonVPN's fixed NAT-PMP gateway address inside the WireGuard tunnel itself - same for every
  # ProtonVPN WireGuard config, unrelated to `namespaceAddress` above (which is VPN-Confinement's
  # own bridge address for reaching *into* the namespace from outside it).
  protonGatewayAddress = "10.2.0.1";
  # VPN-Confinement's own naming convention for the WireGuard interface it creates inside the
  # namespace (see its vpn-up.nix: `ip link add ${netnsName}0 type wireguard`).
  wgInterface = "${namespace}0";
in
{
  # Pinned to a nixpkgs commit that ships qbittorrent-nox `pinnedVersion` - MyAnonamouse is strict
  # about which client versions it allows. A bare commit URL (rather than a branch) means neither
  # `nix flake update` nor Dependabot can move it; bump the commit (and `pinnedVersion`) by hand once
  # MAM allows a newer version - `workarounds.qbittorrent-pin` below opens an issue when nixpkgs has one. No
  # `nixpkgs.follows` on purpose: following would discard the pin entirely.
  flake-file.inputs.nixpkgs-qbittorrent.url = "github:nixos/nixpkgs/5845f98838c97f955775009bea141c8e442b692c";

  my.qbittorrent =
    {
      administrators,
      global ? false,
    }:
    { host, ... }: {
      # Moved here from harmony.nix's own host-level `dataset` list (see its comment) - `user`/
      # `group` here means zfs.nix's generic dataset-attribute consumer recursively chowns
      # `/metalminds/torrents` to qbittorrent on every activation, the same way
      # books/satisfactory-server.nix's own datasets self-heal - no manual `chown -R` needed even
      # after a uid/gid change like this one. `torrents` is a fine candidate for that despite
      # holding 15T: it's a torrent client's data, so almost all of that is a handful of large
      # files rather than a huge file count - the actual cost the recursive walk (see zfs.nix's own
      # `user`/`group` field comment) warns to watch out for.
      #
      # `aclUsers = [ "readarr" ]` grants Bookshelf's own shared `readarr` user (bookshelf.nix)
      # direct ACL access, on top of the plain chown/chmod above - radarr.nix's/sonarr.nix's native
      # `radarr`/`sonarr` users get by fine as real members of the `qbittorrent` GROUP (a genuine,
      # kernel-level `extraGroups` membership, honored by every syscall), but Bookshelf's own Readarr
      # process runs inside a container whose base image does its own internal PUID/PGID privilege
      # drop - and that drop silently discards whatever supplementary groups `--group-add` requested
      # at the OCI-runtime level. Confirmed live via `/proc/<pid>/status` on the actual running
      # Readarr process: `Groups: 1000 31000` - no `31002` (qbittorrent) despite bookshelf.nix's own
      # `--group-add=${qbittorrent gid}`. A plain group grant can never reach this identity; the ACL
      # targets its real UID directly instead, sidestepping the whole question of what groups the
      # container's own entrypoint decides to keep.
      dataset = [
        {
          aclUsers = [ "readarr" ];
          autoSnapshot = false;
          group = "qbittorrent";
          groupWritable = true;
          guestAccess = true;
          name = "torrents";
          pool = "metalminds";
          samba = true;
          units = [ "qbittorrent" ];
          user = "qbittorrent";
        }
        # qBittorrent's profile (`profileDir`): the torrent list and each torrent's fastresume
        # data, so they get ZFS snapshots and the offsite backup. Moved off the root disk once by
        # `migrateFrom` before qBittorrent starts. Ownership only: `qbittorrent`'s group includes
        # radarr, sonarr and oscar, who need `torrents` but not its WebUI settings.
        {
          group = "qbittorrent";
          migrateFrom = "/var/lib/qBittorrent";
          name = "qbittorrent";
          pool = "metalminds";
          units = [ "qbittorrent" ];
          user = "qbittorrent";
        }
      ];

      nixos =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        let
          package = inputs.nixpkgs-qbittorrent.legacyPackages.${pkgs.stdenv.hostPlatform.system}.qbittorrent-nox;
        in
        {
          assertions = [
            {
              assertion = package.version == pinnedVersion;
              message = "nixpkgs-qbittorrent provides qbittorrent-nox ${package.version}, not the pinned ${pinnedVersion}.";
            }
          ];

          services.qbittorrent = {
            inherit package;
            enable = true;
            group = "qbittorrent";
            profileDir = "/metalminds/qbittorrent";

            serverConfig = {
              BitTorrent.Session = {
                DefaultSavePath = "/metalminds/torrents/downloads";
                # Carried over from the gluetun setup's 20-day seed cap (GlobalMaxSeedingMinutes)
                # paired with stopping rather than removing the torrent once it's hit.
                GlobalMaxSeedingMinutes = 28800;
                IgnoreSlowTorrentsForQueueing = true;
                # Same kill-switch intent as the old setup's `Interface=tun0` (gluetun's tunnel
                # interface) - updated to VPN-Confinement's WireGuard interface name. Redundant with
                # the namespace's own netns-level routing/firewall (nothing else exists to bind to
                # in there but `lo` and this), but cheap defense in depth.
                Interface = wgInterface;
                InterfaceName = wgInterface;
                MaxActiveTorrents = 999999999;
                MaxActiveUploads = 999999999;
                ShareLimitAction = "Stop";
                Tags = "cross-seed";
              };

              FileLogger = {
                Age = 1;
                AgeType = 1;
                Backup = true;
                DeleteOld = true;
                Enabled = true;
                MaxSizeBytes = 66560;
                Path = "${config.services.qbittorrent.profileDir}/qBittorrent/logs";
              };

              Network = {
                # qBittorrent's own built-in UPnP/NAT-PMP client, off before (gluetun did its own
                # port forwarding externally) and needs to stay off now for the same reason:
                # qbittorrent-portforward already negotiates and pushes the port from outside, and
                # having both running would fight each other.
                PortForwardingEnabled = false;
              };

              Preferences.WebUI = {
                # Only the addresses nginx's `protected` (Authentik forward-auth) vhost and
                # qbittorrent-portforward actually connect from - NOT `accessibleFrom` above, which
                # would let any other device on that LAN reach the WebUI directly, bypassing both
                # Authentik and qBittorrent's own (deliberately absent, see below) login.
                #   127.0.0.1/::1 - qbittorrent-portforward, confined to this same namespace
                #   192.168.15.0/24 - nginx, connecting from the veth/bridge pair (namespaceAddress/
                #     bridgeAddress) in the default namespace
                AuthSubnetWhitelist = "127.0.0.1/32,::1/128,192.168.15.0/24";
                # qBittorrent's own login is redundant for the whitelisted addresses above (already
                # authenticated by Authentik, or trusted internal automation), so skip it entirely
                # there rather than maintaining a separate Password_PBKDF2 - anything else still hits
                # a real login prompt it has no valid credentials for.
                AuthSubnetWhitelistEnabled = true;
                # Post-login redirects back from Authentik's own domain (auth.silverlight.nexus)
                # legitimately carry a Referer header pointing there rather than here, which
                # qBittorrent's own CSRF check otherwise rejects as a mismatch ("WebUI: Referer
                # header & Target origin mismatch!"), independent of the whitelist above. Authentik's
                # session cookie is the real CSRF/session boundary for the reverse-proxied path;
                # this redundant check just breaks the legitimate SSO redirect flow.
                CSRFProtection = false;
                # `ServerDomains` below only has any effect while this is enabled - turned off
                # because nginx's forwarded Host header didn't reliably satisfy it in practice
                # (qBittorrent's own "Invalid Host header" / blank-page behavior when it doesn't
                # match exactly). `AuthSubnetWhitelist` above is the real access control here
                # anyway; this was only ever defense in depth.
                HostHeaderValidation = false;
                ReverseProxySupportEnabled = true;
                # Host-header allowlist for the WebUI itself - narrows it to the one hostname it's
                # actually reverse-proxied at. Currently inert (see `HostHeaderValidation` above),
                # kept declared for whenever that gets sorted out.
                ServerDomains = "qbittorrent.${host.name}.${host.domain}";
                TrustedReverseProxiesList = "qbittorrent.${host.name}.${host.domain}";
                Username = "oscar";
              };
            };

            user = "qbittorrent";
            webuiPort = port;
          };

          systemd = {
            services = {
              qbittorrent.serviceConfig = {
                # Default umask (022) creates completed-download files/directories `rw-r--r--`/
                # `rwxr-xr-x` - readable by the `qbittorrent` group, but not writable, which starves
                # every OTHER app that reaches in as a group member (rather than as `qbittorrent`
                # itself) of the write access it needs to delete/rename files here on import - see
                # zfs.nix's own `user`/`group` field comment for the actual failure this caused
                # (Readarr's completed-download import). This only fixes NEWLY downloaded content
                # going forward; zfs.nix's own recursive `chmod g+rwX` self-heals what already exists.
                UMask = "0002";
              };

              # gluetun used to sync qBittorrent's listening port to ProtonVPN's NAT-PMP forwarded
              # port automatically; VPN-Confinement has no equivalent, so this replicates it. Runs
              # confined to the same namespace as qBittorrent itself (see `vpn-confinement` above), so
              # it reaches both the WireGuard gateway and qBittorrent's WebUI directly.
              qbittorrent-portforward = {
                description = "Sync qBittorrent's listening port with ProtonVPN's NAT-PMP forwarded port";
                after = [ "qbittorrent.service" ];
                bindsTo = [ "qbittorrent.service" ];
                requires = [ "qbittorrent.service" ];

                serviceConfig = {
                  # The namespace's own firewall (set up by VPN-Confinement) defaults to INPUT DROP and
                  # only auto-opens the static ports declared via `portMappings`/`openVPNPorts` - it has
                  # no way to know about a port ProtonVPN assigns dynamically at runtime. Opening it here
                  # (below) needs CAP_NET_ADMIN despite running as the unprivileged `qbittorrent` user.
                  AmbientCapabilities = [ "CAP_NET_ADMIN" ];
                  CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];

                  # `serviceConfig.ExecStart` isn't auto-wrapped into a script the way the
                  # higher-level `systemd.services.<name>.script` option is - systemd parses a raw
                  # string here as a single argv line, not a shell script, so this has to be an
                  # actual executable path.
                  ExecStart = "${pkgs.writeShellScript "qbittorrent-portforward" ''
                    mapped_port=""
                    for protocol in udp tcp; do
                      output="$(${pkgs.libnatpmp}/bin/natpmpc -g ${protonGatewayAddress} -a 1 0 "$protocol" 60)"
                      mapped="$(printf '%s\n' "$output" | ${pkgs.gnugrep}/bin/grep -oE 'Mapped public port [0-9]+' | ${pkgs.gnugrep}/bin/grep -oE '[0-9]+')"
                      if [ -z "$mapped" ]; then
                        echo "natpmpc did not return a mapped $protocol port from ${protonGatewayAddress}" >&2
                        exit 1
                      fi
                      if [ -z "$mapped_port" ]; then
                        mapped_port="$mapped"
                      elif [ "$mapped_port" != "$mapped" ]; then
                        echo "NAT-PMP returned different ports for udp and tcp: $mapped_port vs $mapped" >&2
                        exit 1
                      fi
                    done

                    # (Re)point a dedicated chain at the current mapped port, rather than tracking the
                    # previous port ourselves - idempotent across repeated runs and self-healing if the
                    # namespace (and thus this chain) gets torn down and recreated.
                    if ! ${pkgs.iptables}/bin/iptables -C INPUT -i ${wgInterface} -j qbittorrent-portforward 2>/dev/null; then
                      ${pkgs.iptables}/bin/iptables -N qbittorrent-portforward 2>/dev/null || true
                      ${pkgs.iptables}/bin/iptables -I INPUT 1 -i ${wgInterface} -j qbittorrent-portforward
                    fi
                    ${pkgs.iptables}/bin/iptables -F qbittorrent-portforward
                    ${pkgs.iptables}/bin/iptables -A qbittorrent-portforward -p tcp --dport "$mapped_port" -j ACCEPT
                    ${pkgs.iptables}/bin/iptables -A qbittorrent-portforward -p udp --dport "$mapped_port" -j ACCEPT

                    # No auth needed - AuthSubnetWhitelist above covers this namespace's own
                    # loopback, which is what this connects from.
                    #
                    # The retries cover a fresh qBittorrent start: `after` only orders this behind
                    # the unit being started, but qBittorrent's WebUI comes up ~1s later ("WebUI will
                    # be started shortly after internal preparations"). Seen live on a switch that
                    # restarted qBittorrent - this ran in that gap, got "connection refused", and
                    # failed the whole activation. Once this call gets through, the WebUI is up for
                    # the `setPreferences` call below too.
                    current_port="$(${pkgs.curl}/bin/curl -fsS --retry 30 --retry-connrefused --retry-delay 1 "http://127.0.0.1:${toString port}/api/v2/app/preferences" \
                      | ${pkgs.jq}/bin/jq -r '.listen_port')"

                    if [ "$current_port" != "$mapped_port" ]; then
                      if ${pkgs.curl}/bin/curl -fsS "http://127.0.0.1:${toString port}/api/v2/app/setPreferences" \
                          --data-urlencode "json={\"listen_port\":$mapped_port,\"random_port\":false}" >/dev/null; then
                        echo "Updated qBittorrent's listen port to $mapped_port (was $current_port)"
                      else
                        echo "Failed to update qBittorrent's listen port to $mapped_port" >&2
                        exit 1
                      fi
                    fi
                  ''}";

                  Group = "qbittorrent";
                  Type = "oneshot";
                  User = "qbittorrent";
                };

                # Its timer starts it every 45s, 40 times in 30 minutes: past harmony's start limit
                # (30 in 30 minutes, harmony.nix), which would refuse the 31st start and let
                # ProtonVPN drop the mapping. A oneshot that runs and exits can't loop, so no limit.
                unitConfig.StartLimitIntervalSec = 0;
              };
            };

            # ProtonVPN reclaims the NAT-PMP mapping after 60s of inactivity; refresh well before
            # that.
            timers.qbittorrent-portforward = {
              description = "Periodically refresh qBittorrent's ProtonVPN NAT-PMP port mapping";

              timerConfig = {
                OnActiveSec = "10s";
                OnUnitActiveSec = "45s";
                Unit = "qbittorrent-portforward.service";
              };

              wantedBy = [ "timers.target" ];
            };
          };

          users = {
            # See bookshelf.nix's comment on readarr's own pinned id for why 31002 (rather than a
            # number under 1000, which is what this used to be pinned to and how it collided with
            # both nix-minecraft's dynamically-allocated `minecraft` group and the unrelated
            # `mandb` system user).
            groups.qbittorrent.gid = 31002;

            users = {
              qbittorrent = {
                description = "qBittorrent service user";
                group = "qbittorrent";
                isSystemUser = true;
                uid = 31002;
              };
            }
            // (lib.genAttrs administrators (user: {
              extraGroups = [ "qbittorrent" ];
            }));
          };

          vpnNamespaces.${namespace} = {
            inherit namespaceAddress;
            enable = true;

            # Deliberately no `accessibleFrom`: nginx and qui both already reach the
            # namespace fine without it, via the connected route the veth pair's own
            # address assignment creates automatically (192.168.15.0/24, dev veth-proton0).
            # Adding the wider LAN here would let any device on it route straight into the
            # namespace and reach qBittorrent's WebUI directly - a real bypass of the
            # Authentik-protected nginx vhost, for something nothing here actually needs.

            portMappings = [
              {
                from = port;
                to = port;
              }
            ];

            wireguardConfigFile = config.age.secrets."Harmony-US-CA-888.conf".path;
          };

        };

      nixosSecrets."Harmony-US-CA-888.conf".rekeyFile = ../../../secrets/Harmony-US-CA-888.conf.age;

      # Describes qBittorrent's own connection details via the `torrent-client` attribute
      # (torrent-client.nix) - this is the ONE place that actually knows them (namespace address,
      # port), so every consumer (radarr.nix/sonarr.nix/bookshelf.nix's own devopsarr terranix
      # download-client resources) reads this entry and formats
      # it into whatever shape its own config needs, rather than this aspect prescribing that shape
      # itself. `namespaceAddress` (not `127.0.0.1`) because every consumer runs in the DEFAULT
      # network namespace, while qBittorrent itself lives inside the `proton0` VPN namespace above -
      # this is the same bridge address nginx's own `upstreamHost` reaches it through, and lands
      # consumers' connections in `192.168.15.0/24`, already covered by `AuthSubnetWhitelist` above
      # (`AuthSubnetWhitelistEnabled = true` skips qBittorrent's own login entirely for it) - so,
      # unlike when qBittorrent ran joined to gluetun's namespace and was reachable only via
      # `127.0.0.1` from outside that same netns, no credential needs to travel through this attribute.
      torrent-client = {
        inherit port;
        host = namespaceAddress;
        kind = "qbittorrent";
      };

      virtual-host = {
        inherit global port;
        group = "Arr Stack";

        homepage = {
          description = "Torrent client";

          widget = {
            type = "qbittorrent";
            # Hit qBittorrent directly inside its VPN namespace rather than through nginx/Authentik,
            # since Homepage's server-side widget fetch has no browser session to pass the
            # forward-auth gate - same reasoning as sonarr.nix's own widget.url override. No
            # username/password/API key needed: the source address this arrives from (the default
            # namespace's own veth/bridge address) falls within `AuthSubnetWhitelist`
            # (192.168.15.0/24) above, same as nginx's own proxied requests, so qBittorrent skips
            # login entirely for it already.
            url = "http://${namespaceAddress}:${toString port}";
          };
        };

        host = host.name;
        icon = "https://raw.githubusercontent.com/qbittorrent/qBittorrent/master/src/icons/qbittorrent-tray.svg";
        label = "qBittorrent";
        name = "qbittorrent";
        protected = true;
        upstreamHost = namespaceAddress;
      };

      vpn-confinement = [
        "qbittorrent"
        "qbittorrent-portforward"
      ];
    };

  # Asked once per (pinned, nixpkgs) version pair: the version is in the title.
  workarounds.qbittorrent-pin =
    let
      upstreamVersion = inputs.nixpkgs.legacyPackages.x86_64-linux.qbittorrent-nox.version;
    in
    {
      body = ''
        qbittorrent-nox is pinned to ${pinnedVersion}, but nixpkgs now ships ${upstreamVersion}. Check
        MyAnonamouse's client whitelist before bumping the nixpkgs-qbittorrent pin and `pinnedVersion` in
        modules/aspects/my/qbittorrent.nix; harmony stays on ${pinnedVersion} until then.
      '';

      obsolete = lib.versionOlder pinnedVersion upstreamVersion;
      title = "qbittorrent-nox is pinned to ${pinnedVersion}, but nixpkgs now ships ${upstreamVersion}";
    };
}

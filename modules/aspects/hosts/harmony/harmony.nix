{
  lib,
  den,
  my,
  ...
}:
{
  den.aspects.harmony = {
    includes = with my; [
      (authentik { global = true; })
      (auto-upgrade { allowReboot = true; })
      (autobrr { })
      (backup {
        applicationKeyId = "004119677af80560000000002";
        bucket = "coppermind-harmony";
      })
      (beszel { administrators = [ "oscar" ]; })
      (bookorbit {
        administrators = [ "oscar" ];
        global = true;
      })
      (bookshelf-audiobooks { })
      (bookshelf-ebooks { })
      # Default latest-lto: the most-used variant, with both kernel and ZFS module in the upstream binary cache. Not
      # server: in practice it only differs by HZ=300 (its PREEMPT_NONE doesn't take effect), and its ZFS module isn't
      # cached upstream. Not the -x86_64-v3 build: same uncached ZFS problem, for no measurable kernel gain.
      (cachyos-kernel { })
      (collabora-online { })
      (dawarich { global = true; })
      (docs { global = true; })
      (home-assistant { global = true; })
      (immich {
        administrators = [ "oscar" ];
        global = true;
      })
      (jellyfin { global = true; })
      (logseq-server { global = true; })
      (mealie { global = true; })
      (nextcloud { global = true; })
      # Trial alongside Nextcloud - see opencloud.nix.
      (opencloud { })
      (paperless {
        administrators = [ "oscar" ];
        global = true;
      })
      (plex { global = true; })
      (postgresql { version = "19"; })
      (profilarr { })
      (prowlarr { })
      (prusa-connect { administrator = "oscar"; })
      (qbittorrent { administrators = [ "oscar" ]; })
      (qui { })
      (radarr { administrators = [ "oscar" ]; })
      # Wired-only server: graphics firmware for the console, plus Realtek NIC firmware in case the
      # onboard Ethernet needs it (Intel NICs need none). No Wi-Fi firmware.
      (rescue-boot {
        firmware = [
          "i915"
          "xe"
          "rtl_nic"
        ];
      })
      (romm {
        administrators = [ "oscar" ];
        global = true;
      })
      (seerr { global = true; })
      (sonarr { administrators = [ "oscar" ]; })
      (storyteller { global = true; })
      (tandoor {
        administrators = [ "oscar" ];
        global = true;
      })
      # Terraform state on its own ZFS dataset.
      (terranix {
        stateDataset = {
          name = "terranix";
          pool = "metalminds";
        };
      })
      (zfs [ "metalminds" ])
      boot
      den.aspects.harmony.provides.minecraft-servers
      dns
      fail2ban
      headplane
      headscale
      homepage
      immich-stack
      lm-sensors
      locale
      mailgun
      meraki
      mousehole
      networkmanager
      nginx
      podman
      rreading-glasses
      samba
      satisfactory-server
      ssh-server
      tailscale
      unpackerr
      vpn-confinement
    ];

    # The shared `books` dataset (used by both Bookshelf instances), `movies` (radarr.nix), `shows`
    # (sonarr.nix), `immich` (immich.nix), `paperless` (paperless.nix), and `torrents`
    # (qbittorrent.nix) are declared in their owning aspects instead of here - see bookshelf.nix's
    # own comment on why that's the more correct owner.
    dataset = [
      # Oscar's personal files (archived device backups, files waiting to go into Immich or
      # Nextcloud), auto-snapshotted and so backed up offsite. Shared over Samba without guest
      # access, since it holds IDs and account recovery codes. No `user`/`group`: zfs.nix would
      # then chown it and add group rw on every activation, opening everything to the whole `users`
      # group. It's owned by oscar instead, set once by hand (`chown -R oscar:users`).
      {
        name = "documents";
        pool = "metalminds";
        samba = true;
      }
    ]
    ++
      map
        (name: {
          inherit name;
          # Both are downloaded media - see zfs.nix's `autoSnapshot`.
          autoSnapshot = false;
          guestAccess = true;
          pool = "metalminds";
          samba = true;
        })
        [
          "music"
          "yarg-charts"
        ];

    nixos = {
      age.rekey.hostPubkey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMkM5uNY0rMy2QMG6IptlxgVl4sQWoeSSNmUp7/f2z1B";
      # The ESP also holds the my.rescue-boot image (up to 512 MiB), so keep fewer
      # generations' kernels + initrds than the default 10.
      boot.loader.systemd-boot.configurationLimit = 5;
      networking.hostId = "7dab76c0";

      # Builds (local, and remote ones for melaan/tensoon/CI) are background work: SCHED_BATCH still gives them all
      # spare CPU but stops them preempting the services when the CPU is contended. The authorizedKeys `nice -n19`
      # below doesn't cover this - `nix-daemon --stdio` as oscar relays to this daemon, which runs the builds. Lowest
      # best-effort I/O priority rather than the idle class, which can starve builds outright on a busy disk.
      nix = {
        daemonCPUSchedPolicy = "batch";
        daemonIOSchedClass = "best-effort";
        daemonIOSchedPriority = 7;
      };

      services = {
        apcupsd.enable = true;
        glances.enable = true;
      };

      # This option defines the first version of NixOS you have installed on this particular machine, and is used to
      # maintain compatibility with application data (e.g. databases) created on older NixOS versions.
      #
      # Most users should NEVER change this value after the initial install, for any reason, even if you've upgraded
      # your system to a new NixOS release.
      #
      # This value does NOT affect the Nixpkgs version your packages and OS are pulled from, so changing it will NOT
      # upgrade your system - see https://nixos.org/manual/nixos/stable/#sec-upgrading for how to actually do that.
      #
      # This value being lower than the current NixOS release does NOT mean your system is out of date, out of support,
      # or vulnerable.
      #
      # Do NOT change this value unless you have manually inspected all the changes it would make to your configuration,
      # and migrated your data accordingly.
      #
      # For more information, see `man configuration.nix` or
      # https://nixos.org/manual/nixos/stable/options#opt-system.stateVersion .
      system.stateVersion = "25.05"; # Did you read the comment?

      # A service stuck in a restart loop never becomes `failed`, so the failed-unit notification
      # (my.beszel's `notify-failure@`) never fires: on 2026-12-28 Authentik crash-looped for 16
      # hours on a port OpenCloud held (#1437).
      # systemd's default limit (5 starts in 10s) misses any loop slower than that; this one gives
      # up after 30 starts in 30 minutes. A fast-retrying service (5s, e.g. headscale, unpackerr)
      # still gets about 3 minutes to wait out a slow dependency at boot. Units that set their own
      # limit (postgresql, nginx, the Minecraft servers, qbittorrent-portforward) keep it; a unit
      # started more often than once a minute, like that last one's timer, must set one.
      systemd.settings.Manager = {
        DefaultStartLimitBurst = 30;
        DefaultStartLimitIntervalSec = "30min";
      };

      # Lets melaan/tensoon (my.remote-builder) and GitHub Actions (.github/workflows/
      # test.yml) offload builds here over SSH. `openssh.authorizedKeys.keys` is a listOf, so this
      # concatenates with oscar's personal login key from userAspect (oscar.nix) rather than
      # replacing it. Each forced command restricts its key to running the nix-daemon's own
      # worker-protocol server - it can't open an interactive shell even though it authenticates as
      # the (trusted-user) oscar account, which is what lets the daemon accept builds/substitutions
      # from it without further restriction. MUST be `nix-daemon --stdio`, not `nix-store --serve`:
      # both remote-builder.nix and the workflow set `protocol = "ssh-ng"`/use the `ssh-ng://` store
      # URI, which makes the client speak the worker protocol over this same SSH session - `--serve`
      # speaks a different, incompatible protocol and the handshake would just fail.
      #
      # The clients' key is the public half my.remote-builder's generator writes next to its
      # generated secret, so `agenix generate` has to have run before harmony evaluates. CI gets its
      # OWN key (not that one) - a standing credential that lives in GitHub's secret store rather
      # than behind the YubiKey/agenix like every other secret in this repo, so it's kept
      # independently revocable/rotatable without touching the real machines' access.
      users.users.oscar.openssh.authorizedKeys.keys = [
        ''command="nice -n19 nix-daemon --stdio",restrict ${lib.removeSuffix "\n" (builtins.readFile ../../../../secrets/generated/remote-builder-harmony-ssh-key.pub)}''
        ''command="nice -n19 nix-daemon --stdio",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIUpLx2LhyMTIrVwH0aWAKg+mav7mBxV1ZrFpN8YKkLT remote-builder-ci@harmony''
      ];
    };

    # This value determines the Home Manager release that your configuration is compatible with. This helps avoid
    # breakage when a new Home Manager release introduces backwards incompatible changes.
    #
    # You can update Home Manager without changing this value. See the Home Manager release notes for a list of state
    # version changes in each release.
    provides.oscar.homeManager.home.stateVersion = "25.05";
  };
}

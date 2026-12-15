{ inputs, my, ... }: {
  flake-file.inputs.nixos-hardware = {
    url = "github:NixOS/nixos-hardware";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  den.aspects.tensoon = {
    includes = with my; [
      (auto-upgrade { allowReboot = false; })
      # Nightly restic backup of /persist to B2. The bucket is created by tensoon's own Terraform
      # (my.terranix, below).
      (backup {
        applicationKeyId = "004119677af80560000000003";
        bucket = "coppermind-tensoon";

        # A read-only btrfs snapshot of @persist, not the live /persist, so state that changes
        # mid-run (NetworkManager, app databases) is captured at one instant. The snapshot path
        # is fixed so restic finds the previous run as its parent. Restore with
        # `restic restore latest:/mnt/btrfs/@persist-restic --target <new /persist>`.
        jobs.persist =
          { pkgs, ... }:
          let
            btrfs = "${pkgs.btrfs-progs}/bin/btrfs";
            snapshot = "/mnt/btrfs/@persist-restic";
          in
          {
            backupCleanupCommand = "if [ -e ${snapshot} ]; then ${btrfs} subvolume delete ${snapshot}; fi";

            # Deletes a snapshot left behind by a run that was killed before cleanup.
            backupPrepareCommand = ''
              if [ -e ${snapshot} ]; then ${btrfs} subvolume delete ${snapshot}; fi
              ${btrfs} subvolume snapshot -r /mnt/btrfs/@persist ${snapshot}
            '';

            # Still preserved locally, just not worth backing up (or restoring on a reinstall):
            # - Pictures: uploaded to Immich (my.immich-upload below, backed up from harmony); the
            #   wallpaper lives in this repo (my/noctalia-wallpaper.jpg). Screenshots, in
            #   Pictures/Screenshots, are neither uploaded nor backed up - they stay local only.
            # - Downloads, and old journal logs.
            # - Per-mount trash folders (`.Trash-<uid>`, e.g. ~/Pictures/.Trash-1000) at any depth:
            #   a pattern without a leading `/` matches anywhere.
            # - Steam's client runtime and caches, which it re-downloads (~4 GiB) - except config
            #   (logins, library folders, controller configs) and userdata (settings, local
            #   saves). The `!` re-includes only work because `Steam/*` excludes the children,
            #   not `Steam` itself.
            exclude = [
              "${snapshot}/home/oscar/.local/share/Steam/*"
              "!${snapshot}/home/oscar/.local/share/Steam/config"
              "!${snapshot}/home/oscar/.local/share/Steam/userdata"
              "${snapshot}/home/oscar/Downloads"
              "${snapshot}/home/oscar/Pictures"
              "${snapshot}/var/log/journal"
              ".Trash-*"
            ];

            # Keep an idle laptop from suspending mid-upload (a closed lid still suspends: logind
            # ignores inhibitors for the lid switch by default).
            inhibitsSleep = true;
            paths = [ snapshot ];
          };
      })
      # BORE scheduler (desktop responsiveness under load), LTO, built for x86-64-v3 (AVX2/FMA/BMI2); covered by the
      # binary cache. Plain latest/latest-lto use EEVDF, not BORE.
      (cachyos-kernel { variant = "bore-lto-x86_64-v3"; })
      # Pictures into harmony's Immich - which is why the `persist` backup above can skip
      # ~/Pictures - except the screenshots Noctalia saves to Pictures/Screenshots.
      (immich-upload {
        apiKey = "pass://Personal/Immich API Key - Auto Upload/API Key";
        folder = "Pictures";
        ignore = "Screenshots/**";
        url = "https://immich.silverlight.nexus";
      })
      # 24/32 of harmony's threads - see the same comment in melaan.nix.
      (remote-builder {
        # MagicDNS name - see the same comment in melaan.nix.
        builder = "harmony";
        hostName = "harmony.ts.silverlight.nexus";
        maxJobs = 24;
        publicHostKey = "c3NoLWVkMjU1MTkgQUFBQUMzTnphQzFsWkRJMU5URTVBQUFBSU1rTTV1Tlkwck15MlFNRzZJcHRseGdWbDRzUVdvZVNTTm1VcDcvZjJ6MUIK";
        speedFactor = 4;

        supportedFeatures = [
          "big-parallel"
          "kvm"
          "nixos-test"
        ];

        system = "x86_64-linux";
      })
      (rescue-boot {
        # `tensoon-reinstall [FLAKE]` in the rescue shell: fetches and runs the real script
        # (reinstall.nix) from FLAKE (any flake reference: a fork, a branch, a local checkout on a
        # USB stick, ...), since the rescue image has no room for its tools. The script installs
        # from that same flake.
        extraPackages = { pkgs, ... }: [
          (pkgs.writeShellScriptBin "tensoon-reinstall" ''
            if [ "$#" -gt 1 ] || [ "''${1:-}" = -h ] || [ "''${1:-}" = --help ]; then
              echo "usage: tensoon-reinstall [FLAKE]   (default: github:OscarMarshall/dotfiles)" >&2
              exit 2
            fi
            flake="''${1:-github:OscarMarshall/dotfiles}"
            echo "Fetching tensoon-reinstall from $flake (needs network unless it's a local path:"
            echo "  iwctl station wlan0 connect <SSID>)"
            exec nix --extra-experimental-features 'nix-command flakes' run \
              --option accept-flake-config true "$flake#tensoon-reinstall"
          '')
        ];
      })
      # Manages tensoon's own B2 bucket (from my.backup); state in /var/lib/terranix, under /persist.
      # Applied in the background on `nixos-rebuild switch` when the Terraform config changes (a
      # failure leaves tensoon-tf-apply failed, not the switch); skipped at boot, where it would
      # mostly fail offline.
      (terranix { applyAtBoot = false; })
      boot
      disko
      fingerprint
      locale
      nautilus
      networkmanager
      noctalia
      noctalia-greeter
      papers
      pipewire
      preservation
      printing
      ssh-server
      tailscale
      umbriel
    ];

    nixos = { config, ... }: {
      imports = [ (inputs.nixos-hardware.nixosModules.framework-intel-core-ultra-series3 or { }) ];
      # tensoon's /etc/ssh/ssh_host_ed25519_key.pub, generated by hand into /persist/etc/ssh/
      # during install. `agenix generate -a && agenix rekey -a` (YubiKey) rekeys against this and
      # writes secrets/rekeyed/tensoon* + secrets/rekeyed/tensoon-home-oscar*.
      age.rekey.hostPubkey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMPbiax7tK64Aiv0bnG8h897s+GTiUNjE/jjuBgXtyRK root@tensoon";
      # The 1 GiB ESP also holds the my.rescue-boot image (up to 512 MiB), so keep fewer
      # generations' kernels + initrds than the default 10.
      boot.loader.systemd-boot.configurationLimit = 5;

      # The PIXA3854 clickpad defaults to libinput's "button-areas" click method: a physical press
      # is a right-click only in the bottom-right corner, finger count ignored. Umbriel exposes no
      # click-method setting, so force "clickfinger" (1 finger = left, 2 = right, 3 = middle) at the
      # libinput layer. ModelAppleTouchpad is the only override that flips libinput's default; it
      # also drops the software button areas, which is the point. Matched by I2C vendor/product so
      # nothing else is touched. (GNOME hosts get clickfinger from Mutter and need no quirk.)
      environment.etc."libinput/local-overrides.quirks".text = ''
        [Framework 13 PIXA3854 clickpad - clickfinger]
        MatchUdevType=touchpad
        MatchBus=i2c
        MatchVendor=0x093A
        MatchProduct=0x1343
        ModelAppleTouchpad=1
      '';

      # The sudo "lecture" is shown once per user, tracked by a marker under /var/db/sudo that
      # this host's tmpfs root drops every boot - so it lectures on the first sudo after each
      # reboot. Turn it off.
      security.sudo.extraConfig = "Defaults lecture = never";

      # A short power-button press opens Noctalia's session panel (bound as XF86PowerOff in
      # my.umbriel) instead of an instant poweroff; hold it to force off. Closing the lid
      # suspends (S3 only - see the hibernation note below).
      services.logind.settings.Login = {
        HandleLidSwitch = "suspend";
        HandlePowerKey = "ignore";
        HandlePowerKeyLongPress = "poweroff";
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
      #
      # Set during the initial install - confirm against `nixos-version` on the installer and match.
      system.stateVersion = "26.11";

      # Hibernation is OFF. Twice (Nov and Dec 2026) btrfs was corrupted beyond repair right after a
      # hibernate -> resume (parent transid mismatches: the resumed kernel reused metadata blocks its
      # own trees still referenced). The second time there was no boot between hibernate and resume
      # and rollback-home was already ordered after resume, so it looks like resume itself is broken
      # on this hardware/kernel. Re-enable only as an experiment, with backups: try the stock NixOS
      # kernel and newer firmware, and scrub after several hibernate/resume cycles.
      systemd.sleep.settings.Sleep = {
        AllowHibernation = "no";
        AllowHybridSleep = "no";
        AllowSuspendThenHibernate = "no";
      };

      # `/` is tmpfs and `/etc/shadow` is not persisted, so a manual `passwd root` would be lost
      # on reboot. Give root the same declarative password as oscar (the age secret), so there's
      # always a working recovery login without persisting mutable user state.
      users.users.root.hashedPasswordFile = config.age.secrets.oscar-hashed-password.path;
    };

    # This value determines the Home Manager release that your configuration is compatible with. This helps avoid
    # breakage when a new Home Manager release introduces backwards incompatible changes.
    #
    # You can update Home Manager without changing this value. See the Home Manager release notes for a list of state
    # version changes in each release.
    provides.oscar.homeManager.home.stateVersion = "26.11";
  };
}

{ inputs, my, ... }: {
  flake-file.inputs.nixos-hardware = {
    url = "github:NixOS/nixos-hardware";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  den.aspects.melaan = {
    includes = with my; [
      (auto-upgrade { allowReboot = false; })
      # BORE scheduler (desktop responsiveness under load), LTO, built for x86-64-v3 (AVX2/FMA/BMI2); covered by the
      # binary cache. Plain latest/latest-lto use EEVDF, not BORE.
      (cachyos-kernel { variant = "bore-lto-x86_64-v3"; })
      # 24/32 of harmony's threads - leaves headroom for its own services (Jellyfin/Plex/Immich/
      # etc.) while still giving builds real throughput for source-heavy rebuilds.
      (remote-builder {
        # MagicDNS name (my.tailscale/my.headscale) instead of the bare "harmony" ssh-client.nix
        # alias - that alias is per-user home-manager config, invisible to the nix-daemon (root)
        # that actually opens this connection, and only resolved on LAN besides. This works from
        # anywhere the tailnet reaches, and root can resolve it too via systemd-resolved's
        # tailscale-installed split-DNS for the ts.silverlight.nexus suffix.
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
      (rescue-boot { })
      boot
      gnome
      locale
      networkmanager
      pipewire
      printing
      steam
      tailscale
    ];

    nixos = {
      imports = [ (inputs.nixos-hardware.nixosModules.framework-12-13th-gen-intel or { }) ];
      age.rekey.hostPubkey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILqFHtkApjVtbJj4hR4sEyHJhwrZ74+gR3OviJk9VxYb";
      # The ESP also holds the my.rescue-boot image (up to 512 MiB), so keep fewer
      # generations' kernels + initrds than the default 10.
      boot.loader.systemd-boot.configurationLimit = 5;

      services = {
        flatpak.enable = true;
        openssh.enable = true;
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
    };

    # This value determines the Home Manager release that your configuration is compatible with. This helps avoid
    # breakage when a new Home Manager release introduces backwards incompatible changes.
    #
    # You can update Home Manager without changing this value. See the Home Manager release notes for a list of state
    # version changes in each release.
    provides = {
      adelline.homeManager.home.stateVersion = "25.05";
      oscar.homeManager.home.stateVersion = "25.05";
    };
  };
}

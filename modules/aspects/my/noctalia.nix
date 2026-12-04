# Noctalia v5 - a native Wayland desktop shell (bar, launcher, control center, notifications, lock
# screen, wallpaper, clipboard history). Runs on top of a compositor; on tensoon that is Umbriel
# (my.umbriel). v5 is in beta; the flake input tracks `main`.
#
# The flake's modules `disabledModules` the nixpkgs ones and default `programs.noctalia.package` to
# the flake's own source build (matches the "follow main" choice). Point `package` at `pkgs.noctalia`
# if the source rebuilds get tiresome.
#
# As with my.umbriel, the home-manager module is wired via `home-manager.sharedModules` on the NixOS
# side, and the user-facing `programs.noctalia` settings live under `homeManager`.
{ inputs, ... }:
let
  # The flake's source build plus local fixes. Shared by the NixOS and home-manager modules (the
  # latter's user service is what actually runs the shell and its lock screen) so both resolve to
  # one build.
  #
  # noctalia-fingerprint-resume.patch: the lock screen's fingerprint retry budget (3) only resets
  # when a lock starts, but a lock spans every suspend-then-hibernate wake. fprintd fails the
  # in-flight verify around each transition ("Cannot run while suspended", "transfer timed out"),
  # each failure counts as a retry, and by the time the lid opens after hibernating the lock screen
  # says "Fingerprint disabled (too many attempts)". The patch gives device errors their own
  # 3-error cap that resets on every wake, so the 3-try no-match cap holds for the whole lock (no
  # fresh tries from cycling the lid) and a persistently failing sensor still stops re-arming
  # (upstream 2df0dd64b9 capped error retries on purpose). Each wake also gets a fresh one-shot
  # reclaim of the reader: a single failed claim otherwise disabled fingerprint until a new lock or
  # a wrong password (upstream #5277). Drop it once upstream handles this.
  noctaliaPackage =
    pkgs:
    inputs.noctalia.packages.${pkgs.stdenv.hostPlatform.system}.default.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ./noctalia-fingerprint-resume.patch ];
    });
in
{
  flake-file.inputs.noctalia = {
    url = "github:noctalia-dev/noctalia";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  my.noctalia = {
    # Noctalia's mutable state, for ephemeral-root hosts. `preserve` (modules/aspects/my/preserve.nix)
    # is inert without my.preservation.
    #   ~/.config/noctalia       GUI-mutable settings + custom palettes
    #   ~/.local/state/noctalia  runtime settings.toml, the launcher's ranking (usage_counts.json,
    #                            recently_used.json), clipboard + notification history, and
    #                            plugins/ - the enabled community plugins' checkout (re-fetched if
    #                            missing) and plugins/data/, where VPN Manager keeps its
    #                            trusted-network list and default VPN (noctalia.pluginDataDir())
    includes = [
      ({ user, ... }: {
        preserve.users.${user.userName}.directories = [
          ".config/noctalia"
          ".local/state/noctalia"
        ];
      })
    ];

    homeManager = { config, pkgs, ... }: {
      programs.noctalia = {
        enable = true;
        package = noctaliaPackage pkgs;

        # Promoted from the Noctalia settings menu (~/.local/state/noctalia/settings.toml).
        # Runtime edits through the UI still take precedence; this is the declarative baseline.
        # Left in the runtime file on purpose: config_version (metadata), the lockscreen_widgets
        # editor geometry, and wallpaper.last (Noctalia's own recently-used history - fine to lose
        # on tensoon's per-boot state wipe).
        #
        # wallpaper.default/.monitors below point at ~/Pictures/wallpaper.jpg - an ordinary file the
        # user drops in by hand, not something Home Manager manages, so there's no /nix/store path
        # to rot under GC.
        settings = {
          # Bar layout: audio visualiser + media on the left, date/weather/notifications in the
          # centre; right side is keyboard-layout + caffeine + system indicators (the clipboard,
          # wallpaper and brightness buttons were removed via the UI).
          bar.default = {
            center = [
              "date"
              "clock"
              "weather"
              "notifications"
            ];

            end = [
              "tray"
              "keyboard_layout"
              "caffeine"
              "network"
              "bluetooth"
              "volume"
              "battery"
              "session"
            ];

            start = [
              "control-center"
              "launcher"
              "workspaces"
              "media"
              "audio_visualizer"
            ];
          };

          # Idle staging (Noctalia drives this off the compositor's idle-notify). Each named block
          # is one stage; `timeout` is seconds of inactivity, `locked_timeout` applies once the
          # session is already locked. `suspend` runs shell.session.power.suspend
          # (systemctl suspend-then-hibernate), so: 5 min -> lock, 6 -> screen off, 15 -> suspend,
          # +30 more in S3 -> hibernate (HibernateDelaySec, tensoon.nix). Bump the timeouts if this
          # is too eager.
          idle.behavior = {
            lock = {
              action = "lock";
              enabled = true;
              timeout = 300;
            };

            screen-off = {
              action = "screen_off";
              enabled = true;
              locked_timeout = 60;
              timeout = 360;
            };

            suspend = {
              action = "suspend";
              enabled = true;
              timeout = 900;
            };
          };

          location.auto_locate = true;
          # Custom lockscreen widgets are off. Their editor geometry (per-output pixel coords) is
          # deliberately left in the runtime settings.toml rather than promoted here.
          lockscreen_widgets.enabled = false;
          nightlight.enabled = true;
          # Community plugin: VPN Manager (github.com/noctalia-dev/community-plugins). Adds a bar
          # indicator, panel and `vpn` launcher provider for NetworkManager VPN connections of any
          # protocol, plus auto connect/disconnect keyed on a trusted-network list. Noctalia fetches
          # it from the built-in "community" source on first start and re-materialises it after
          # tensoon's per-boot state wipe (ensureEnabledMaterialized); the nixos block below adds its
          # optional GUI helpers and the `preserve` entry at the top keeps its plugins/data
          # (trusted networks, default VPN) across reboots. Per-plugin toggles (auto_connect_enabled,
          # poll_interval_seconds, ...) are left to the UI.
          plugins.enabled = [ "andrewdems/vpn-manager" ];

          shell = {
            # Short tags for the keyboard-layout widget in place of the full XKB description.
            keyboard_layout.custom_labels = {
              "English (US)" = "US";
              "English (programmer Dvorak)" = "DV";
            };

            # Session panel: only these four buttons (replaces Noctalia's default set). Lock-and-suspend
            # locks first, then runs power.suspend: suspend-then-hibernate - S3 now, hibernate after the
            # HibernateDelaySec in tensoon.nix. Variants: the everyday action is primary, logout is
            # secondary, and the two that kill the whole session are destructive.
            session = {
              actions = [
                {
                  action = "logout";
                  variant = "secondary";
                }
                {
                  action = "lock_and_suspend";
                  variant = "primary";
                }
                {
                  action = "reboot";
                  variant = "destructive";
                }
                {
                  action = "shutdown";
                  variant = "destructive";
                }
              ];

              power.suspend = "systemctl suspend-then-hibernate";
            };

            # "Setup wizard done" is tracked by a marker in ~/.local/state/noctalia, which tensoon's
            # tmpfs root drops every boot - so the "Welcome to Noctalia" panel pops on every login.
            # Every real setting is already declared here, so switch the wizard off.
            setup_wizard_enabled = false;
          };

          # Bundled Catppuccin; `auto` follows the system/location light-dark schedule.
          theme = {
            builtin = "Catppuccin";
            mode = "auto";
            source = "builtin";
          };

          # Since Stylix was removed, Noctalia's own templates theme external apps. gtk3/gtk4 drop a
          # noctalia.css next to gtk.css and flip `gsettings color-scheme` + adw-gtk3 on mode change;
          # qt writes a qt6ct colour scheme; umbriel writes ~/.config/umbriel/noctalia.toml, which
          # my.umbriel pulls in via `[include]`. The nixos block below installs adw-gtk3, dconf and
          # qt6ct. Not enabled: ghostty/starship/emacs - their apply.sh edits config files that are
          # read-only Home Manager symlinks here.
          theme.templates = {
            builtin_ids = [
              "gtk3"
              "gtk4"
              "qt"
              "umbriel"
            ];

            enable_builtin_templates = true;
          };

          # The only monitor tensoon's laptop panel identifies as. `default` is what a fresh
          # settings.toml (see comment above) starts from after every reboot's tmpfs wipe.
          wallpaper = {
            default.path = "${config.home.homeDirectory}/Pictures/wallpaper.jpg";
            monitors.eDP-1.path = "${config.home.homeDirectory}/Pictures/wallpaper.jpg";
          };

          weather.unit = "imperial";

          widget = {
            clock.anchor = true;
            date.format = "{:%F}";
            keyboard_layout.show_glyph = false;
            media.hide_when_no_media = true;
            network.show_label = false;
            notifications.hide_when_no_unread = true;
            volume.show_label = false;
            weather.show_condition = false;
          };
        };

        # User service, PartOf graphical-session.target - Umbriel brings it up via autostart too;
        # the service keeps it supervised and restarted on failure.
        systemd.enable = true;
      };
    };

    nixos = { pkgs, ... }: {
      imports = [ inputs.noctalia.nixosModules.default ];

      # adw-gtk3 / qt6ct: runtime support for the Noctalia gtk/qt theme templates (see
      # settings.theme.templates) - adw-gtk3 is the light/dark GTK theme the gtk template switches
      # to; qt6ct reads the colour scheme the qt template drops in ~/.config/qt6ct/colors/.
      #
      # networkmanagerapplet / zenity: optional helpers for the VPN Manager plugin
      # (settings.plugins.enabled). nmcli and nmtui-edit already come from my.networkmanager; with
      # nm-connection-editor present the plugin opens the graphical connection editor instead of
      # nmtui-edit in a terminal, and zenity gives its config-import action a GUI file picker
      # (otherwise it falls back to a typed path / pasted config).
      #
      # networkmanagerapplet also ships nm-applet, an unrelated systray daemon the VPN Manager
      # plugin never invokes - Noctalia's own bar already has a `network` widget. Its
      # nm-applet.desktop autostart entry only sets NotShowIn=KDE;GNOME;COSMIC, so under Umbriel
      # (none of those) it starts anyway and duplicates that bar widget. Strip just the autostart
      # entry so nm-connection-editor (what the plugin actually shells out to) stays put.
      environment.systemPackages = [
        pkgs.adw-gtk3
        (pkgs.networkmanagerapplet.overrideAttrs (old: {
          postInstall = (old.postInstall or "") + ''
            rm -f $out/etc/xdg/autostart/nm-applet.desktop
          '';
        }))
        pkgs.qt6Packages.qt6ct
        pkgs.zenity
      ];

      home-manager.sharedModules = [ inputs.noctalia.homeModules.default ];

      programs = {
        dconf.enable = true;

        noctalia = {
          # The NixOS `enable` is separate from the home-manager one; without it the module's whole
          # config block (recommendedServices included) is inert.
          enable = true;
          package = noctaliaPackage pkgs;
          # NetworkManager, bluetooth, UPower and power-profiles-daemon - the services Noctalia's
          # control center drives.
          recommendedServices.enable = true;
        };
      };

      qt = {
        enable = true;
        platformTheme = "qt5ct";
      };
    };

    # State of the services recommendedServices turns on (NetworkManager's is my.networkmanager's).
    preserve.directories = [
      "/var/lib/bluetooth" # pairings
      "/var/lib/power-profiles-daemon" # last selected profile
      "/var/lib/upower" # battery history
    ];
  };
}

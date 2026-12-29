{
  lib,
  inputs,
  my,
  ...
}:
let
  profileName = "default";
in
{
  den.aspects.oscar.provides.zen-browser = { user, ... }: {
    includes = [ my.zen-browser ];

    homeManager.programs.zen-browser = {
      # The nixpkgs Firefox wrapper (which this flake reuses) hard-sets
      # MOZ_LEGACY_PROFILES=1, forcing the profile root to ~/.zen. But this flake's HM module
      # writes profiles.ini / user.js under $XDG_CONFIG_HOME/zen, so none of `profiles.*` ever
      # took effect. Blanking the var (Gecko treats empty as unset) moves Zen onto ~/.config/zen
      # where the module already writes. `env` is injected after the wrapper's own --set, so it
      # wins. Existing ~/.zen profile is abandoned - extensions
      # return via the force_installed policy, logins via Proton Pass.
      env.MOZ_LEGACY_PROFILES = "";

      policies = {
        AutofillAddressEnabled = false;
        # Updates come from `nix flake update` + rebuild; the browser's own
        # updater can't write into the read-only /nix/store install anyway.
        DisableAppUpdate = true;
        DisableFeedbackCommands = true;
        DisableFirefoxStudies = true;
        DisablePocket = true;
        DisableTelemetry = true;
        DontCheckDefaultBrowser = true;

        EnableTrackingProtection = {
          Cryptomining = true;
          Fingerprinting = true;
          Locked = true;
          Value = true;
        };

        ExtensionSettings =
          let
            mkExtension = slug: {
              install_url = "https://addons.mozilla.org/firefox/downloads/latest/${slug}/latest.xpi";
              installation_mode = "force_installed";
            };
          in
          {
            "78272b6fa58f4a1abaac99321d503a20@proton.me" = mkExtension "proton-pass";
            "@testpilot-containers" = mkExtension "multi-account-containers";
            "addon@darkreader.org" = mkExtension "darkreader";
            "firefox@tampermonkey.net" = mkExtension "tampermonkey";
            "jid1-MnnxcxisBPnSXQ@jetpack" = mkExtension "privacy-badger17";
            "uBlock0@raymondhill.net" = mkExtension "ublock-origin";
            "{7a7a4a92-a2a0-41d1-9fd7-1e92480d612d}" = mkExtension "styl-us";
          };

        NoDefaultBookmarks = true;
        OfferToSaveLogins = false;
      };

      profiles.${profileName}.settings = {
        "browser.contentblocking.category" = "standard";
        # Zen's own wheel/touchpad scroll delta runs fast on the Framework 13 panel even under
        # Umbriel's scroll_factor; 50 = 0.5x the Firefox default of 100.
        "mousewheel.default.delta_multiplier_x" = 50;
        "mousewheel.default.delta_multiplier_y" = 50;
        "sidebar.visibility" = "hide-sidebar";
        "signon.rememberSignons" = false;
        "zen.view.compact.enable-at-startup" = true;
        "zen.workspaces.continue-where-left-off" = true;
        "zen.workspaces.force-container-workspace" = true;
      };

      setAsDefaultBrowser = true;
    };

    # The profile, at ~/.config/zen now that MOZ_LEGACY_PROFILES is cleared above. `preserve`
    # (modules/aspects/my/preserve.nix) is inert without my.preservation.
    preserve.users.${user.userName}.directories = [ ".config/zen" ];
  };

  workarounds.zen-legacy-profiles = {
    body = ''
      The zen-browser flake's wrapper no longer sets MOZ_LEGACY_PROFILES. Drop
      `env.MOZ_LEGACY_PROFILES = ""` in modules/aspects/users/oscar/zen-browser.nix, after checking
      Zen still uses ~/.config/zen.
    '';

    obsolete =
      !lib.hasInfix "MOZ_LEGACY_PROFILES" (
        builtins.toJSON inputs.zen-browser.packages.x86_64-linux.twilight.makeWrapperArgs or [ ]
      );
  };
}

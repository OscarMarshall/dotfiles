# Nextcloud's desktop sync client, as a user service in the graphical session (tray icon via the
# StatusNotifierItem host, e.g. Noctalia's tray). Its login token goes to the Secret Service
# (gnome-keyring).
#
# The account and its one folder pairing are created by `nextcloud-client-setup`, a oneshot that
# runs the client's own command-line account setup before the client starts. It passes no app
# password - that would sit in its argv, readable by any local user via /proc/<pid>/cmdline - so
# the account starts signed out: tray icon -> "Log in" -> browser login is the one step left on a
# new machine. The client keeps its own nextcloud.cfg (it rewrites it, so a read-only Home Manager
# file would break it); the setup only ever adds to it:
# - Once the account exists, every later run exits with "Account ... already exists!" - expected,
#   hence the `-` on ExecStart. It also re-adds the account at next login if it's removed in the
#   client, so drop this aspect to stop syncing for good.
# - It refuses a non-empty local folder, so on a machine where `folder` already has files, move
#   them out, log out and back in (or `systemctl --user start nextcloud-client-setup`), then move
#   them back in to be uploaded. It doesn't create the remote folder either.
#
# Sync is two-way: a local delete deletes on the server too (recoverable from Nextcloud's trash
# bin, and the server's own backups).
{ lib, ... }: {
  my.nextcloud-client =
    {
      # Relative to the user's home.
      folder,
      # Path on the server, e.g. "/Documents". Must already exist there.
      remoteFolder,
      # e.g. "https://nextcloud.example.com".
      url,
      # The Nextcloud user ID (not the display name).
      userId,
    }:
    { user, ... }: {
      homeManager =
        { config, ... }:
        let
          cfg = config.services.nextcloud-client;
        in
        {
          services.nextcloud-client = {
            enable = true;
            startInBackground = true;
          };

          systemd.user.services.nextcloud-client-setup = {
            Install.WantedBy = [ "graphical-session.target" ];

            Service = {
              ExecStart =
                "-"
                + lib.escapeShellArgs [
                  (lib.getExe' cfg.package "nextcloud")
                  # Without it, a session with no tray yet makes the client open its main window -
                  # which doesn't exist in setup mode, so it segfaults right after saving the
                  # account, before adding the folder pairing.
                  "--background"
                  "--serverurl"
                  url
                  "--userid"
                  userId
                  "--localdirpath"
                  "${config.home.homeDirectory}/${folder}"
                  "--remotedirpath"
                  remoteFolder
                  "--isvfsenabled"
                  "0"
                ];

              Type = "oneshot";
            };

            Unit = {
              After = [ "graphical-session-pre.target" ];
              # Before the client, or it would forward these options to the running instance.
              Before = [ "nextcloud-client.service" ];
              Description = "Add the Nextcloud account and ~/${folder} sync pairing if missing";
              PartOf = [ "graphical-session.target" ];
            };
          };
        };

      # Account and folder pairings. Each synced folder keeps its own sync journal
      # (`.sync_*.db`) inside itself, so the folder itself must be preserved too. `preserve`
      # (modules/aspects/my/preserve.nix) is inert without my.preservation.
      preserve.users.${user.userName}.directories = [ ".config/Nextcloud" ];
    };
}

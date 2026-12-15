# Nextcloud's desktop sync client, as a user service in the graphical session (tray icon via the
# StatusNotifierItem host, e.g. Noctalia's tray). Its login token goes to the Secret Service
# (gnome-keyring). Two oneshots run before it at every login:
#
# `nextcloud-client-setup` runs the client's own command-line account setup, creating the account
# and its one folder pairing. The client keeps its own nextcloud.cfg (it rewrites it, so a
# read-only Home Manager file would break it); this only ever adds to it:
# - Once the account exists, every later run exits with "Account ... already exists!" - expected,
#   hence the `-` on ExecStart. It also re-adds the account at next login if it's removed in the
#   client, so drop this aspect to stop syncing for good.
# - It refuses a non-empty local folder, so on a machine where `folder` already has files, move
#   them out, rerun it (below) or log out and back in, then move them back in to be uploaded. It
#   doesn't create the remote folder either - the password service below does.
# - Never while the client runs (an ExecCondition skips it then): it would forward these options to
#   the running instance, which then quits on "already exists". So to rerun it after fixing a
#   non-empty folder: `systemctl --user stop nextcloud-client`, then
#   `systemctl --user start nextcloud-client-setup nextcloud-client`.
#
# `nextcloud-client-password` (with `appPassword`) keeps the keyring entry the client reads its
# login from equal to that app password in Proton Pass - at login, and every 15 minutes - so Pass
# is the source of truth. The client only reads the keyring at startup (a 401 later makes it ask
# for a browser login instead), so when the entry changes it also restarts the client. Rotating:
# Nextcloud -> Settings -> Security -> "Create new app password", put it in Pass, revoke the old
# one; each machine catches up within 15 minutes. One app password can serve every machine, but
# then Nextcloud's "Wipe device" on it wipes all of them - revoke instead.
#
# The password never touches an argv - the client's own `--apppassword` would put it in
# /proc/<pid>/cmdline, readable by any local user: `pass-cli run` hands it over in the
# environment, and the script compares it with the shell builtin `[` and pipes it to `secret-tool`
# on stdin. While pass-cli is logged out or the keyring is locked, runs fail and the next retries.
#
# Sync is two-way: a local delete deletes on the server too (recoverable from Nextcloud's trash
# bin, and the server's own backups).
{ lib, ... }: {
  my.nextcloud-client =
    {
      # Relative to the user's home.
      folder,
      # Path on the server, e.g. "/Documents" (one level; created if missing when `appPassword` is
      # set).
      remoteFolder,
      # e.g. "https://nextcloud.example.com".
      url,
      # The Nextcloud user ID (not the display name).
      userId,
      # Optional `pass://<vault>/<item>/<field>` reference to a Nextcloud app password; without it,
      # log in from the tray icon once per machine.
      appPassword ? null,
    }:
    { user, ... }: {
      homeManager =
        { config, pkgs, ... }:
        let
          cfg = config.services.nextcloud-client;
          secret-tool = lib.getExe' pkgs.libsecret "secret-tool";

          # The client reads its password with qtkeychain (libsecret backend) under service
          # `Nextcloud`, key `<user>:<url>/:<account id>` (src/libsync/creds/abstractcredentials.cpp
          # keychainKey, src/gui/creds/webflowcredentials.cpp). The account id is the `<n>\url=`
          # prefix of the matching account in nextcloud.cfg.
          syncPassword = pkgs.writeShellScript "nextcloud-client-sync-password" ''
            set -euo pipefail
            cfg=${lib.escapeShellArg "${config.xdg.configHome}/Nextcloud/nextcloud.cfg"}
            # Exact string comparison, not a regex: `<n>\url=<url>`, with or without a trailing /.
            id=$([ -f "$cfg" ] && ${lib.getExe pkgs.gawk} -v want=${lib.escapeShellArg (lib.removeSuffix "/" url)} '
              {
                i = index($0, "\\url=")
                n = substr($0, 1, i - 1)
                v = substr($0, i + 5)
                if (i > 1 && n ~ /^[0-9]+$/ && (v == want || v == want "/")) { print n; exit }
              }
            ' "$cfg" || true)
            if [ -z "$id" ]; then
              echo "no ${url} account in nextcloud.cfg yet" >&2
              exit 1
            fi
            key=${lib.escapeShellArg "${userId}:${lib.removeSuffix "/" url}/:"}"$id"
            restart=

            # `|| true`: no entry yet is just a mismatch.
            current=$(${secret-tool} lookup user "$key" server Nextcloud type plaintext || true)
            if [ "$current" != "$NEXTCLOUD_APP_PASSWORD" ]; then
              printf '%s' "$NEXTCLOUD_APP_PASSWORD" | ${secret-tool} store \
                --label=${lib.escapeShellArg "Nextcloud ${userId}@${url}"} \
                user "$key" server Nextcloud type plaintext
              echo "Updated the app password in the keyring"
              restart=1
            fi

            # The client's own setup doesn't create the remote folder, and syncs nothing (404s) until
            # it exists. MKCOL: 201 = created, 405 = already there. The credentials go to curl as a
            # config file on stdin (printf is a builtin), never in an argv.
            pw=''${NEXTCLOUD_APP_PASSWORD//\\/\\\\}
            pw=''${pw//\"/\\\"}
            status=$(printf 'user = "%s:%s"\n' ${lib.escapeShellArg userId} "$pw" |
              ${lib.getExe pkgs.curl} -sS -K - -X MKCOL -o /dev/null -w '%{http_code}' \
                ${lib.escapeShellArg "${lib.removeSuffix "/" url}/remote.php/dav/files/${userId}${remoteFolder}"})
            case "$status" in
              201)
                echo "Created ${remoteFolder} on the server"
                restart=1
                ;;
              405) ;;
              *)
                echo "Creating ${remoteFolder} on the server failed: HTTP $status" >&2
                exit 1
                ;;
            esac

            if [ -n "$restart" ]; then
              # A no-op at login (the client isn't up yet). --no-block: this unit is ordered before
              # the client, so waiting for its restart job here would deadlock.
              ${lib.getExe' pkgs.systemd "systemctl"} --user try-restart --no-block nextcloud-client.service
            fi
          '';
        in
        lib.mkMerge [
          {
            services.nextcloud-client = {
              enable = true;
              startInBackground = true;
            };

            systemd.user.services.nextcloud-client-setup = {
              Install.WantedBy = [ "graphical-session.target" ];

              Service = {
                # Never while the client runs - see the top of this file. Also covers a Home Manager
                # switch that changes this unit, and the password service pulling it in.
                ExecCondition = "${lib.getExe' pkgs.bash "bash"} -c '! ${lib.getExe' pkgs.systemd "systemctl"} --user --quiet is-active nextcloud-client.service'";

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
                Before = [ "nextcloud-client.service" ];
                Description = "Add the Nextcloud account and ~/${folder} sync pairing if missing";
                PartOf = [ "graphical-session.target" ];
              };
            };
          }

          (lib.mkIf (appPassword != null) {
            systemd.user = {
              services.nextcloud-client-password = {
                Install.WantedBy = [ "graphical-session.target" ];

                Service = {
                  # Same quoting and keyring provider as my.immich-upload's: `Environment=` splits
                  # at spaces, and pass-cli must look for its DB key where my.proton-pass put it.
                  Environment = map (assignment: ''"${assignment}"'') [
                    "NEXTCLOUD_APP_PASSWORD=${appPassword}"
                    "PROTON_PASS_LINUX_KEYRING=${config.home.sessionVariables.PROTON_PASS_LINUX_KEYRING}"
                  ];

                  ExecStart = lib.escapeShellArgs [
                    (lib.getExe' config.services.proton-pass-agent.package "pass-cli")
                    "run"
                    "--"
                    syncPassword
                  ];

                  Type = "oneshot";
                };

                Unit = {
                  # The account (and so its id in nextcloud.cfg) must exist first; the client must
                  # start after, as it only reads the keyring at startup.
                  After = [ "nextcloud-client-setup.service" ];
                  Before = [ "nextcloud-client.service" ];
                  Description = "Sync the Nextcloud app password from Proton Pass into the keyring";
                  PartOf = [ "graphical-session.target" ];
                  # Ordering only binds jobs queued together, and a Home Manager switch starts new
                  # units one at a time - without this, the first run raced the setup and found no
                  # account. On the timer it's a no-op: the setup skips itself while the client runs.
                  Wants = [ "nextcloud-client-setup.service" ];
                };
              };

              timers.nextcloud-client-password = {
                Install.WantedBy = [ "timers.target" ];

                Timer = {
                  OnCalendar = "*:0/15";
                  Persistent = true;
                };

                Unit.Description = "Sync the Nextcloud app password from Proton Pass every 15 minutes";
              };
            };
          })
        ];

      # Account and folder pairings. Each synced folder keeps its own sync journal
      # (`.sync_*.db`) inside itself, so the folder itself must be preserved too. `preserve`
      # (modules/aspects/my/preserve.nix) is inert without my.preservation.
      preserve.users.${user.userName}.directories = [ ".config/Nextcloud" ];
    };
}

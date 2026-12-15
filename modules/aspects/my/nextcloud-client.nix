# Nextcloud's desktop sync client, as a user service in the graphical session (tray icon via the
# StatusNotifierItem host, e.g. Noctalia's tray). Which folders sync where is set up in the client
# itself, not here: it rewrites its own nextcloud.cfg, so a read-only Home Manager file would break
# it. Its login token goes to the Secret Service (gnome-keyring).
#
# One-time setup per machine: tray icon -> "Log in" -> the server URL, which opens the browser for
# Nextcloud's login flow; then pick the local and remote folders to pair. Sync is two-way: a local
# delete deletes on the server too (recoverable from Nextcloud's trash bin, and the server's own
# backups).
{
  my.nextcloud-client = { user, ... }: {
    homeManager.services.nextcloud-client = {
      enable = true;
      startInBackground = true;
    };

    # Account and folder pairings. Each synced folder keeps its own sync journal
    # (`.sync_*.db`) inside itself, so the folder itself must be preserved too. `preserve`
    # (modules/aspects/my/preserve.nix) is inert without my.preservation.
    preserve.users.${user.userName}.directories = [ ".config/Nextcloud" ];
  };
}

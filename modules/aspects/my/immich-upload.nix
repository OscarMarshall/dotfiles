# Uploads a folder in the user's home (e.g. Pictures) to Immich every 15 minutes with the official
# CLI, so it lands in the Immich library - which harmony backs up - and the host's own backup can
# skip it. `immich upload` hashes local files and asks the
# server which it already has, so each run only uploads new ones; it never deletes anything, and
# skips hidden folders (e.g. .Trash-1000).
#
# A user service, since the API key is the user's own: it's read from the user's Proton Pass
# (my.proton-pass) on every run by `pass-cli run`, never written to disk. While pass-cli is logged
# out or its keyring locked (e.g. after a fingerprint-only login), runs fail and the next one
# retries.
#
# One-time setup: Immich -> Account Settings -> API Keys -> "New API Key" with the `user.read` and
# `asset.upload` permissions (the CLI checks for exactly these), then save it in Proton Pass at
# `apiKey`.
{ lib, ... }: {
  my.immich-upload =
    {
      # `pass://<vault>/<item>/<field>` reference to the API key.
      apiKey,
      # Relative to the user's home.
      folder,
      # Immich's public URL; the CLI discovers the API endpoint from it.
      url,
      # Optional glob, relative to any depth of `folder`, for files to leave alone (e.g.
      # "Screenshots/**"); the CLI takes only one, matched as `**/<ignore>`.
      ignore ? null,
    }:
    {
      homeManager =
        { config, pkgs, ... }:
        let
          directory = "${config.home.homeDirectory}/${folder}";
        in
        {
          systemd.user = {
            services.immich-upload = {
              Service = {
                # pass-cli resolves the reference in IMMICH_API_KEY before starting the CLI. The
                # keyring provider must match my.proton-pass's, or pass-cli looks for its DB key
                # in the wrong store. Quoted: systemd splits `Environment=` at spaces, and item
                # titles (so `pass://` references) often have them.
                Environment = map (assignment: ''"${assignment}"'') [
                  "IMMICH_API_KEY=${apiKey}"
                  "IMMICH_INSTANCE_URL=${url}"
                  "PROTON_PASS_LINUX_KEYRING=${config.home.sessionVariables.PROTON_PASS_LINUX_KEYRING}"
                ];

                ExecStart = lib.escapeShellArgs (
                  [
                    (lib.getExe' config.services.proton-pass-agent.package "pass-cli")
                    "run"
                    "--"
                    (lib.getExe' pkgs.immich-cli "immich")
                    "upload"
                    "--recursive"
                    "--no-progress"
                  ]
                  ++ lib.optionals (ignore != null) [
                    "--ignore"
                    ignore
                  ]
                  ++ [ directory ]
                );

                Type = "oneshot";
              };

              Unit.Description = "Upload ${directory} to Immich";
            };

            timers.immich-upload = {
              Install.WantedBy = [ "timers.target" ];

              Timer = {
                OnCalendar = "*:0/15";
                # Catch up after the laptop was asleep or off.
                Persistent = true;
              };

              Unit.Description = "Upload ${directory} to Immich every 15 minutes";
            };
          };
        };
    };
}

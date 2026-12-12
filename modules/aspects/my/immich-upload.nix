# Uploads a local folder (e.g. ~/Pictures, where Noctalia saves screenshots) to Immich every 15
# minutes with the official CLI, so it lands in the Immich library - which harmony backs up - and
# the host's own backup can skip it. `immich upload` hashes local files and asks the server which
# it already has, so each run only uploads new ones; it never deletes anything, and skips hidden
# folders (e.g. .Trash-1000).
#
# One-time setup per host: Immich -> Account Settings -> API Keys -> "New API Key" with the
# `user.read` and `asset.upload` permissions (the CLI checks for exactly these). Then
# `agenix edit secrets/immich-upload-api-key-<host>.age` (needs the YubiKey), paste the key, and
# `agenix rekey -a`.
{
  my.immich-upload =
    {
      directory,
      # Immich's public URL; the CLI discovers the API endpoint from it.
      url,
      # Runs as this user, so it reads `directory` with that user's permissions.
      user,
    }:
    { host, ... }:
    let
      secretName = "immich-upload-api-key-${host.name}";
    in
    {
      nixos = { config, pkgs, ... }: {
        systemd = {
          services.immich-upload = {
            description = "Upload ${directory} to Immich";
            after = [ "network-online.target" ];
            environment.IMMICH_INSTANCE_URL = url;

            script = ''
              IMMICH_API_KEY="$(< "$CREDENTIALS_DIRECTORY/api-key")"
              export IMMICH_API_KEY
              exec ${pkgs.immich-cli}/bin/immich upload --recursive --no-progress ${directory}
            '';

            serviceConfig = {
              # Read by systemd itself, so the root-only decrypted secret is fine.
              LoadCredential = "api-key:${config.age.secrets.${secretName}.path}";
              # ProtectSystem=strict leaves /tmp read-only otherwise.
              PrivateTmp = true;
              ProtectHome = "read-only";
              ProtectSystem = "strict";
              Type = "oneshot";
              User = user;
            };

            wants = [ "network-online.target" ];
          };

          timers.immich-upload = {
            timerConfig = {
              OnCalendar = "*:0/15";
              # Catch up after the laptop was asleep or off.
              Persistent = true;
            };

            wantedBy = [ "timers.target" ];
          };
        };
      };

      secrets.${secretName}.rekeyFile = ../../../secrets + "/${secretName}.age";
    };
}

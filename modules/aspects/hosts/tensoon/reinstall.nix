# Disaster recovery for tensoon: rebuild the whole machine from GitHub + the B2 backup of /persist.
#
#   tensoon-restore-persist [--snapshot ID] DIR
#     Restores /persist from restic (my.backup's `persist` job, see tensoon.nix) into an empty DIR.
#     The B2 credentials and restic password are decrypted with the YubiKey (the agenix master
#     identity) from the encrypted copies in this repo, so it needs nothing from the old machine.
#     Installed on tensoon too, for test restores: `sudo tensoon-restore-persist /mnt/btrfs/restore-test` (on disk -
#     `/` and `/tmp` are a 2 GiB tmpfs), then delete it.
#
#   tensoon-reinstall
#     DESTRUCTIVE. Wipes the disk, formats it with disk.nix's layout, restores /persist into it,
#     installs this flake's tensoon config and re-enrolls the YubiKey for LUKS. Run from the rescue
#     image (my.rescue-boot), whose `tensoon-reinstall [FLAKE]` launcher fetches this package
#     from FLAKE (default github:OscarMarshall/dotfiles) - the rescue image has no room for disko/restic itself (initrd size limit).
#     Installs from the same flake revision the script came from, so layout and system match.
#
# Both are also flake packages: `nix run .#tensoon-restore-persist -- DIR`.
{ config, inputs, ... }:
let
  build = config.flake.nixosConfigurations.tensoon.config.system.build;
in
{
  den.aspects.tensoon.nixos =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      inherit (disk.content) partitions;
      backup = config.services.restic.backups.persist;
      disk = config.disko.devices.disk.main;
      reinstall = pkgs.writeShellApplication {
        name = "tensoon-reinstall";

        runtimeInputs = [
          pkgs.btrfs-progs
          pkgs.coreutils
          pkgs.cryptsetup
          pkgs.gptfdisk
          # No nixos-install-tools: use the rescue image's own `nixos-install` (upstream Nix - see
          # my.rescue-boot on why not Lix with a `/mnt` store).
          pkgs.systemd
          pkgs.util-linux
          restorePersist
        ];

        text = ''
          disk=${lib.escapeShellArg disk.device}
          root_part=${lib.escapeShellArg partitions.root.device}
          swap_part=${lib.escapeShellArg partitions.swap.device}
          root_mapper=/dev/mapper/${lib.escapeShellArg partitions.root.content.name}

          [ "$(id -u)" -eq 0 ] || { echo "Run as root." >&2; exit 1; }
          [ -b "$disk" ] || { echo "$disk not found - is this tensoon?" >&2; exit 1; }
          command -v nixos-install >/dev/null || { echo "nixos-install not found - run from the rescue image." >&2; exit 1; }

          cat <<EOF
          This ERASES $disk ($(lsblk -dno SIZE,MODEL "$disk")) and rebuilds tensoon from
          ${inputs.self.rev or inputs.self.dirtyRev or "an unknown revision"} plus the latest /persist backup.

          You need: network (iwctl station wlan0 connect <SSID>), and the YubiKey plugged in
          (it decrypts the backup credentials and is re-enrolled for LUKS).
          EOF
          read -rp "Type 'tensoon' to erase the disk: " answer
          [ "$answer" = tensoon ] || { echo "Aborted."; exit 1; }

          umask 077
          while :; do
            read -rsp "New LUKS passphrase: " pass1; echo
            read -rsp "Repeat: " pass2; echo
            [ -n "$pass1" ] && [ "$pass1" = "$pass2" ] && break
            echo "Empty or didn't match, try again."
          done
          # disk.nix's luks `passwordFile`.
          printf '%s' "$pass1" > /tmp/luks.key
          unset pass1 pass2
          trap 'shred -u /tmp/luks.key 2>/dev/null || true' EXIT

          echo "== Wiping $disk"
          umount -R /mnt 2>/dev/null || true
          swapoff -a || true
          for m in /dev/mapper/crypt*; do
            if [ -e "$m" ]; then cryptsetup close "$m"; fi
          done
          # disko recreates the same partitions at the same offsets and skips formatting any that
          # still have a LUKS/swap/vfat header, so the old headers must go too. 16 MiB covers
          # LUKS2's primary and secondary (at 16 KiB) headers.
          for p in "$disk"-part*; do
            if [ -b "$p" ]; then dd if=/dev/zero of="$p" bs=1M count=16 conv=fsync status=none; fi
          done
          wipefs -af "$disk"
          sgdisk --zap-all "$disk"
          udevadm settle

          echo "== Formatting and mounting (disk.nix)"
          ${build.formatMount}/bin/disko-format-mount

          # rollback-home (my.preservation) resets /home to @home-blank every boot, but only creates
          # it itself when @home is missing too - disko just created @home, so snapshot it while empty.
          top="$(mktemp -d)"
          mount -o subvol=/ "$root_mapper" "$top"
          btrfs subvolume snapshot -r "$top/@home" "$top/@home-blank"
          umount "$top"

          echo "== Restoring /persist"
          tensoon-restore-persist /mnt/persist

          echo "== Installing tensoon"
          nixos-install --root /mnt --flake ${inputs.self}#tensoon --no-root-passwd --no-channel-copy \
            --option accept-flake-config true

          echo "== Enrolling the YubiKey for LUKS (touch it when it blinks)"
          for part in "$root_part" "$swap_part"; do
            systemd-cryptenroll --unlock-key-file=/tmp/luks.key --fido2-device=auto "$part" \
              || echo "WARNING: FIDO2 enrollment failed for $part; the passphrase still works." >&2
          done

          echo "Done. Remove the rescue media if any, then reboot."
        '';
      };
      restorePersist = pkgs.writeShellApplication {
        name = "tensoon-restore-persist";

        runtimeInputs = [
          pkgs.age
          pkgs.age-plugin-yubikey
          pkgs.coreutils
          pkgs.findutils
          pkgs.restic
        ];

        text = ''
          usage() {
            echo "usage: tensoon-restore-persist [--snapshot ID] DIR" >&2
            echo "Restores tensoon's /persist from ${backup.repository} into DIR (must be empty)." >&2
            exit 2
          }

          snapshot=latest
          while [ "$#" -gt 0 ]; do
            case "$1" in
              --snapshot) snapshot="''${2:?}"; shift 2 ;;
              -h | --help) usage ;;
              -*) usage ;;
              *) break ;;
            esac
          done
          [ "$#" -eq 1 ] || usage
          target="$1"

          # Never restore over live data (e.g. the running /persist).
          mkdir -p "$target"
          if [ -n "$(find "$target" -mindepth 1 -maxdepth 1 -print -quit)" ]; then
            echo "$target is not empty; refusing to restore into it." >&2
            exit 1
          fi

          umask 077
          work="$(mktemp -d)"
          trap 'shred -u "$work"/* 2>/dev/null; rm -rf "$work"' EXIT

          echo "Decrypting the B2 credentials and restic password - touch the YubiKey (and enter its PIN) when asked."
          age -d -i ${../../../../secrets/yubikey-identity.pub} -o "$work/b2.env" \
            ${../../../../secrets/generated/backup-b2-env-tensoon.age}
          age -d -i ${../../../../secrets/yubikey-identity.pub} -o "$work/password" \
            ${../../../../secrets/generated/backup-restic-password-tensoon.age}

          set -a
          # shellcheck disable=SC1091 # decrypted at runtime
          source "$work/b2.env"
          set +a
          export RESTIC_REPOSITORY=${lib.escapeShellArg backup.repository}
          export RESTIC_PASSWORD_FILE="$work/password"
          export RESTIC_CACHE_DIR="$work/cache"

          # The backup is of a read-only snapshot at a fixed path (tensoon.nix); restore that
          # directory's contents, not the path itself.
          snapshot_path=${lib.escapeShellArg (lib.head backup.paths)}
          restic restore "$snapshot:$snapshot_path" --host tensoon --path "$snapshot_path" \
            --target "$target" --verify
          echo "Restored $snapshot into $target."
        '';
      };
    in
    {
      environment.systemPackages = [ restorePersist ];

      system.build = {
        tensoonReinstall = reinstall;
        tensoonRestorePersist = restorePersist;
      };
    };

  flake.packages.x86_64-linux = {
    tensoon-reinstall = build.tensoonReinstall;
    tensoon-restore-persist = build.tensoonRestorePersist;
  };
}

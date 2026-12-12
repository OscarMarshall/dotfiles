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
      # Takes the restore step as an argument so checks.tensoon-reinstall can swap in one that
      # needs neither the YubiKey nor B2.
      mkReinstall =
        restorePersist:
        pkgs.writeShellApplication {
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
        mkTensoonReinstall = mkReinstall;
        tensoonReinstall = mkReinstall restorePersist;
        tensoonRestorePersist = restorePersist;
      };
    };

  flake.packages.x86_64-linux = {
    tensoon-reinstall = build.tensoonReinstall;
    tensoon-restore-persist = build.tensoonRestorePersist;
  };

  # Runs the real tensoon-reinstall twice against a VM disk that carries tensoon's by-id name: once
  # on a blank disk, then again over that old layout with a new passphrase (a real reinstall). Only
  # the parts that can't run in a sandbox are stand-ins: the restore (YubiKey + B2) just drops a
  # marker into /persist, and nixos-install only records its arguments. FIDO2 enrollment fails
  # without a key, which the script only warns about.
  perSystem =
    { lib, pkgs, ... }:
    let
      diskName = lib.removePrefix "/dev/" tensoon.disko.devices.disk.main.device;
      fakeInstall = pkgs.writeShellScriptBin "nixos-install" ''
        echo "$@" > /tmp/nixos-install.args
      '';
      fakeRestore = pkgs.writeShellScriptBin "tensoon-restore-persist" ''
        set -eu
        if [ -n "$(ls -A "$1")" ]; then echo "$1 is not empty" >&2; exit 1; fi
        echo restored > "$1/restored"
      '';
      tensoon = config.flake.nixosConfigurations.tensoon.config;
    in
    {
      checks.tensoon-reinstall = pkgs.testers.runNixOSTest {
        name = "tensoon-reinstall";

        nodes.machine = {
          environment.systemPackages = [
            (build.mkTensoonReinstall fakeRestore)
            (lib.hiPrio fakeInstall) # over the VM's own nixos-install
            pkgs.btrfs-progs
            pkgs.cryptsetup
          ];

          services.udev.extraRules = ''
            KERNEL=="vdb", SYMLINK+="${diskName}"
            KERNEL=="vdb[0-9]*", SYMLINK+="${diskName}-part%n"
          '';

          # tensoon's 34 GiB swap partition plus a few GiB of root; sparse, so it costs little.
          virtualisation = {
            emptyDiskImages = [ 40960 ];
            memorySize = 2048;
          };
        };

        testScript = ''
          def reinstall(passphrase):
              machine.succeed(f"printf 'tensoon\\n{passphrase}\\n{passphrase}\\n' | tensoon-reinstall >&2")

          def opens(part, passphrase):
              return machine.execute(
                  f"printf '%s' {passphrase} > /tmp/k && "
                  f"cryptsetup open --test-passphrase --key-file /tmp/k /dev/disk/by-partlabel/disk-main-{part}"
              )[0] == 0

          machine.wait_for_unit("multi-user.target")
          machine.succeed("udevadm settle && test -b /dev/${diskName}")

          with subtest("blank disk"):
              reinstall("first")
              machine.succeed("test -f /mnt/persist/restored")

          # Leave state behind like a used machine; the script must cope with it still mounted/open.
          machine.succeed("echo old > /mnt/persist/old && touch /mnt/home/old /mnt/boot/old")

          with subtest("over the old layout, with a new passphrase"):
              reinstall("second")

          with subtest("both LUKS containers were reformatted"):
              for part in ["root", "swap"]:
                  assert opens(part, "second"), f"{part}: new passphrase doesn't open it"
                  assert not opens(part, "first"), f"{part}: old LUKS header survived"

          with subtest("filesystems are fresh"):
              machine.succeed('test "$(ls -A /mnt/persist)" = restored')
              machine.succeed('test -z "$(ls -A /mnt/home)"')
              machine.fail("test -e /mnt/boot/old")
              machine.succeed("findmnt -no FSTYPE /mnt/boot | grep -qx vfat")
              machine.succeed("blkid -o value -s TYPE /dev/mapper/cryptswap | grep -qx swap")

          with subtest("@home-blank is an empty read-only snapshot"):
              machine.succeed(
                  "mkdir -p /tmp/top && mount -o subvol=/ /dev/mapper/cryptroot /tmp/top && "
                  "btrfs property get -ts /tmp/top/@home-blank ro | grep -qx ro=true && "
                  'test -z "$(ls -A /tmp/top/@home-blank)" && umount /tmp/top'
              )

          with subtest("installs tensoon from the script's own flake, and cleans up the key"):
              machine.succeed("grep -q -- '--root /mnt --flake /nix/store/[^ ]*#tensoon' /tmp/nixos-install.args")
              machine.fail("test -e /tmp/luks.key")
        '';
      };
    };
}

# NixOS Configuration with Den

This repository contains my personal system configurations for multiple machines using Nix, managed through the
[Den](https://denful.github.io/den) aspect-oriented configuration framework.

## Systems

- **harmony** (x86_64-linux): Home server running media services, Minecraft servers, and infrastructure
- **melaan** (x86_64-linux): Framework laptop with GNOME desktop
- **tensoon** (x86_64-linux): Framework 13 laptop running the Noctalia/Umbriel Wayland shell, on a disko + LUKS +
  preservation (ephemeral root) disk layout

## Quick Start

### Prerequisites

- [Nix](https://nixos.org/download.html) with flakes enabled
- A NixOS system

### Clone and Build

```console
git clone https://github.com/OscarMarshall/dotfiles.git
cd dotfiles
```

### Apply Configuration

**NixOS systems (harmony, melaan, tensoon):**

```console
sudo nixos-rebuild switch --flake .#<hostname>
```

### Validate Configuration

```console
# Evaluate every output and run the flake's checks (formatting, flake.nix drift, DNS uniqueness)
nix flake check

# Build each host
nix build .#nixosConfigurations.harmony.config.system.build.toplevel
nix build .#nixosConfigurations.melaan.config.system.build.toplevel
nix build .#nixosConfigurations.tensoon.config.system.build.toplevel

# Show available outputs
nix flake show

# Format code
nix fmt
```

## Architecture

This repository uses **Den**, an aspect-oriented configuration system built on flake-parts. Configuration is organized
into composable aspects:

### Aspects Structure

- **`modules/aspects/hosts/`**: Host-specific configurations (one aspect per host)
- **`modules/aspects/users/`**: User-specific configurations (one aspect per user)
- **`modules/aspects/my/`**: Reusable service and feature aspects (~55 total)
- **`modules/aspects/defaults.nix`**: Default includes applied to all configurations

### Configuration Classes

Each aspect can provide configuration for different targets using these classes:

- **`os`**: OS-level configuration (currently NixOS only)
- **`nixos`**: NixOS-specific configuration only
- **`homeManager`**: Home Manager configuration (cross-platform user environment)

### Den Attributes

Data one aspect produces for others to consume (rather than NixOS or Home Manager config) is declared as a Den attribute
(`den.attributes.<name>`, formerly "quirks"): e.g. `virtual-host` (nginx/Homepage/DNS/Authentik), `dataset` (ZFS, Samba,
backups), `port-forward` (Meraki), `listen-port` (port collision check), `torrent-client`, `vpn-confinement` and
`preserve`. Each is declared, with its record shape documented, in its own file under `modules/aspects/my/`. Most are
typed (`den.attributes.<name>.type`), so a misspelt field or a wrong value fails in the aspect that emitted it;
`dataset` and `virtual-host` use `attributeRecord` (`modules/attribute-record.nix`), which keeps unset optional fields
absent for readers that test them with `?`.

Evaluation fails when two services claim the same port (`my.listen-port`, on every host): it reads the ports in
`virtual-host` and `port-forward` records, and `listen-port` entries for the ones a service picks by itself (an internal
API, a metrics server). Declare those too when adding a service; the check only knows declared ports.

### Host Aspects

Each host declares which services and features to enable:

```nix
# modules/aspects/hosts/harmony/harmony.nix
den.aspects.harmony = {
  includes = with my; [
    nginx
    (minecraft-servers { administrators = [ "oscar" ]; })
    (qbittorrent { administrators = [ "oscar" ]; })
    plex
    # ... more aspects
  ];
};
```

### User Aspects

Each user declares their environment and applications:

```nix
# modules/aspects/users/oscar/oscar.nix
den.aspects.oscar = { host, lib, ... }: {
  user.description = "Oscar Marshall";

  includes = [
    my.emacs
    my.git
  ] ++ lib.optionals (host.graphical or false) [ my.discord my.ghostty ];
};
```

Use an aspect function signature (`{ host, lib, ... }:`) when you need context-aware conditional logic.

## Key Features

### Services

- **Media**: Plex, Jellyfin, Radarr, Sonarr, Prowlarr, Unpackerr, Autobrr, qui
- **Retro games**: RomM, with Igir (`sudo systemctl start romm-igir`) verifying and sorting ROMs from the `romm` share's
  `igir/inbox/` against No-Intro/Redump DATs in `igir/dats/`; clients can download ROMs converted to another format
  (rom-converto)
- **Documents**: Paperless-ngx, behind Authentik forward-auth
- **Reading**: BookOrbit for ebooks, comics/manga and audiobooks, with Authentik SSO, Kobo sync, a KOReader plugin and
  OPDS
- **Downloads**: native qBittorrent confined with VPN-Confinement, Mousehole keeping MAM's seen-IP in sync with the same
  VPN egress
- **Gaming**: Minecraft servers
- **Files (trial)**: OpenCloud (`my.opencloud`) running alongside Nextcloud on its own hostname, admin-only, to see
  whether it can replace it; shares Collabora Online, which now trusts each WOPI client by name (`alias_groups`)
- **Home Automation**: Home Assistant, with SSO via Authentik's `auth_oidc` integration
- **Infrastructure**: Nginx reverse proxy with Let's Encrypt, Samba file sharing, ZFS storage, offsite backups
  (Restic/Backblaze B2)
- **Remote builds**: a self-hosted Headscale coordination server on harmony (`my.headscale`) puts every host on one
  tailnet (`my.tailscale`, joined by signing in through Authentik), so melaan/tensoon can offload CPU-heavy builds to
  harmony (`my.remote-builder`) from anywhere - no SSH (or anything else) exposed to the WAN. CI
  (`.github/workflows/test.yml`) joins the same tailnet per-run to offload its Linux builds too. Headplane
  (`my.headplane`) is the tailnet's web admin UI, behind Authentik. `ssh <host>` aliases (`my.ssh-client`) use each
  host's tailnet name (`<host>.ts.silverlight.nexus`), so they work away from home too; tailscaled's UDP port 41641 is
  open on every host and forwarded to harmony on the Meraki, so peers connect directly instead of through a DERP relay

The VPN input and service confinement opt-in are provided by a reusable `my.vpn-confinement` aspect, while qBittorrent
declares the `proton0` namespace directly in its own aspect.

### Desktop

- **GNOME** on melaan (Wayland, via NixOS)
- **Noctalia/Umbriel**: a native Wayland shell (bar, launcher, control center, notifications, lock screen) on a
  wlroots/SceneFX compositor, on tensoon
- **Applications**: Emacs, Ghostty terminal, Zen Browser, Discord, Steam, Krita, PrusaSlicer
- **Office**: LibreOffice (`my.office`, for oscar and adelline) for documents in the Nextcloud-synced `~/Documents`,
  offline; same engine as harmony's Collabora Online, which stays the choice for shared/co-edited documents
- **Framework laptop** support via nixos-hardware

### Development

- **Emacs** with doom configuration
- **Git** with per-machine configuration
- **GPG** and SSH setup
- **Shell**: Fish shell via Home Manager
- **AI coding agents**: Claude Code (`my.claude`) and OpenCode (`my.opencode`) for oscar on every host; both share the
  MCP servers in `my.mcp-servers`. OpenCode's provider auth, sessions and prompt history (`~/.local/share/opencode`,
  `~/.local/state/opencode`) are persisted on tensoon's ephemeral home - run `opencode auth login` once per machine to
  connect a provider

## Secrets Management

Secrets are managed with [ragenix](https://github.com/yaxitech/ragenix) (age encryption) extended by
[agenix-rekey](https://github.com/oddlama/agenix-rekey). A YubiKey acts as the single master identity; host keys are
derived automatically. Primitive secrets are encrypted to the YubiKey. Mark a primitive secret `intermediary = true`
only if it is exclusively consumed by generators (never referenced directly by services). Template secrets (env files,
JSON configs) are generated from primitives and then rekeyed per host.

The dev shell (automatically activated by [direnv](https://direnv.net/) via the `.envrc` in the repo root) provides the
`agenix` CLI tool from agenix-rekey, which is the single script needed to add/update/generate/rekey secrets.

> **Note**: Editing primitive secrets, running `agenix generate`, and running `agenix rekey` require physical YubiKey
> access and must be performed by a human.

```console
# Edit or create a primitive secret (human only — requires YubiKey)
agenix edit secrets/<name>.age
git add secrets/<name>.age

# Generate template secrets from primitives (human only — requires YubiKey)
agenix generate -a

# Rekey all secrets for all hosts and commit (human only — requires YubiKey)
agenix rekey -a
```

### Secrets Architecture

- **Primitive secrets** (`secrets/*.age`): encrypted to the YubiKey master identity. Add `intermediary = true` only if
  the secret is exclusively consumed by generators.
- **Template secrets**: generated from primitives by `agenix generate` into `secrets/generated/`, then rekeyed via
  `agenix rekey -a` into `secrets/rekeyed/<hostname>/` for the host's OS-level secrets, and
  `secrets/rekeyed/<hostname>-home-<username>/` for a user's embedded Home Manager secrets. These are kept as separate
  directories (rather than sharing one) because `agenix rekey`'s local storage mode deletes any file in a directory it
  doesn't recognize as one of that node's own secrets — sharing a directory between the OS and Home Manager nodes would
  cause each to delete the other's secrets as "orphans".
- **`secrets` class**: use in host/user/service aspects to declare secrets — preferred over setting `age.secrets`
  directly. Forwarded to `age.secrets` on all platforms (NixOS, Home Manager) by `defaults.nix`.
- **`nixosSecrets` class**: used in user/host aspects for NixOS-only secrets (e.g. hashed passwords). Forwarded only to
  `nixos.age.secrets`, never to Home Manager configs. Prefer `secrets` unless the secret must be excluded from non-NixOS
  hosts.

Each host that consumes rekeyed secrets must declare `age.rekey.hostPubkey` in its host aspect.

## Infrastructure as Code (Terranix/OpenTofu)

Some live services aren't configured through Nix directly, but through their own APIs — Authentik SSO clients, \*arr app
wiring, DNS records, the Meraki router. These are managed as Terraform/OpenTofu config instead, generated from Nix via
[terranix](https://terranix.org) (see `modules/terranix.nix`). Any aspect can contribute resources by declaring a
`terranix` field, the same way it would declare `nixos`/`homeManager`.

Every public DNS record for a host is a CNAME to its `dynamic-ipv4-record` (`modules/den.nix`), an IPv4-only A record
the host keeps pointed at its public IPv4 itself with its `dynamic-ipv4-record` service (`modules/aspects/my/dns.nix`);
Terraform doesn't manage that one. Not a CNAME to the Meraki's dynamic-DNS name: that also resolves to the router's own
IPv6 address, where nothing serves HTTPS (port forwarding is IPv4-only), and clients that don't fall back to IPv4 failed
there.

Each host that uses this gets its own `nix run .#<host>-tf*` commands (currently only `harmony-tf`):

```console
sudo nix run .#harmony-tf.plan      # preview changes
sudo nix run .#harmony-tf           # apply
sudo nix run .#harmony-tf.destroy
nix develop .#harmony-tf            # shell with opentofu
nix build .#harmony-tf.config       # inspect the generated config.tf.json
```

The `nix run .#<host>-tf*` commands only work when run **as root on the host itself** (e.g. `sudo` on harmony, never
from a dev laptop): both Terraform state and the decrypted secrets env file live on the host's own local ZFS
dataset/`/run/agenix`, not in this repo or on the YubiKey master identity. `harmony-tf-apply.service` also plans and
applies automatically on every `nixos-rebuild switch` that changes anything Terraform-relevant, so running these by hand
is normally only needed to preview a change or investigate a failure — a plan containing any destroy action is never
auto-applied; it fails the service instead, which posts a Discord message like any failed unit on harmony (`my.beszel`).

## Local Snapshots (ZFS)

Every service on harmony keeps its state in its own ZFS dataset on `metalminds`; only regenerable data (caches, logs,
Nix-generated config) stays on the root disk, which is plain ext4 with no snapshots or backup. That includes the shared
Postgres cluster (the `postgresql` dataset). A service moving off the root disk sets `migrateFrom` on its dataset, for a
one-time copy of its old directory, removed again once the old directory is deleted (see `modules/aspects/my/zfs.nix`).
A service that stores absolute paths to its own data (Plex) keeps its old path instead: `bindTo` mounts the dataset
there inside the service only. Regenerable caches inside a dataset (Plex's previews, Immich's thumbnails) are listed in
its `cache`: they stay on the root disk and are bind-mounted back into the service. A dataset's `user`/`group` make it
belong to its service's user; only datasets other users write into through the group (the Samba shares and `torrents`)
also set `groupWritable = true`, so an app's own state stays private to it.

harmony takes automatic ZFS snapshots (frequent, hourly, daily, weekly and monthly) of every declared dataset except
large ones of downloadable, non-personal data (videos, music, books, rhythm-game charts), whose `dataset` declaration
sets `autoSnapshot = false;`. The same datasets are the ones backed up offsite (below). A value set by hand with
`zfs set com.sun:auto-snapshot` is reset at the next boot, or when any dataset's `autoSnapshot` changes. Past versions
of a file can be copied straight out of `/metalminds/<dataset>/.zfs/snapshot/<snapshot>/`.

## Offsite Backups (Restic/Backblaze B2)

Every ZFS dataset that gets local snapshots is also backed up offsite: `autoSnapshot = false;` (large downloadable,
non-personal data) turns off both. Backups read ZFS snapshots of every dataset taken at the same instant, not the live
files, so nothing is copied mid-write: SQLite databases and the whole Postgres cluster recover from them as after a
power cut, and a service's files always match its database. A dataset's `backup` field only carries settings (restic job
options, steps to run just before and after its snapshot, and restore settings), as an attribute set or a
`{ config, pkgs, ... }: {...}` function. A service whose Postgres database lives in the shared cluster sets
`postgres = "<database>";`, so restoring its dataset also restores that database from the same night — see
`modules/aspects/my/zfs.nix` for the full `dataset` record shape. The `my.backup` aspect
(`modules/aspects/my/backup.nix`) picks up every such dataset on a host and turns it into a `services.restic.backups`
job against a [Backblaze B2](https://www.backblaze.com/cloud-storage) bucket, with a 30-day Object Lock retention policy
so even a compromised restic key can't delete recent backups.

```nix
# modules/aspects/hosts/<hostname>/<hostname>.nix
(backup {
  bucket = "<globally-unique-b2-bucket-name>";
  applicationKeyId = "<bucket-scoped Backblaze application key ID>"; # omit (defaults to null) until the key exists
})
```

Credentials: an account-level Backblaze application key (shared across every host — there's one Backblaze account, so
its ID is a plain constant in `backup.nix` itself, not a per-host parameter) authenticates the `b2` Terraform provider
that creates the bucket; a second, bucket-scoped key (per host, named `backup-b2-application-key-<hostname>`) is what
restic actually uses day to day. The bucket-scoped key can't exist before its bucket does, so a new host's bootstrap
order is: wire in `my.backup` with just `bucket` set, `sudo nix run .#<hostname>-tf` to create the bucket (see
[Infrastructure as Code](#infrastructure-as-code-terranixopentofu) above), create the bucket-scoped key against it, then
set `applicationKeyId` and rebuild. Until `applicationKeyId` is set, no restic jobs are scheduled at all — see
`backup.nix`'s own comments for why that matters.

### Backing up now

`sudo backup <job>` (`sudo backup mealie`; `backup` alone lists the jobs, and `sudo backup --all` runs the whole nightly
backup now) runs a backup job now instead of waiting for the nightly timer — with its own snapshot, taken with the
Postgres cluster's for a service that uses it — showing its log as it goes (for a dataset, restic's progress every 5
seconds, each line marked with the dataset it's uploading), and failing if the backup does. It runs alongside the
nightly backup or another manual one, from its own snapshot, and only refuses while one of its datasets is being
restored.

### Restoring

`restore` puts back any backed-up dataset on its host (run as root; `restore` alone lists them, and fish completes
dataset names, `--undo` and each dataset's ZFS snapshots):

```bash
sudo restore <dataset>                    # list its restore points, oldest first; restores nothing
sudo restore <dataset> 2026-12-21 14:00   # the newest point at or before that time (any `date -d` time)
sudo restore <dataset> latest             # the newest point
sudo restore <dataset> @<snapshot>        # one local snapshot, as listed
sudo restore <dataset> <restic-id>        # one restic backup, as listed
sudo restore <dataset> --undo             # take back the latest restore; again for the one before
```

Restore points are the dataset's local ZFS snapshots (`snapshot`), its backups' own snapshots kept on the host
(`backup`), and older backups only in B2 (`download`). `--backup` leaves out the plain snapshots; for a dataset whose
backups run a step first (Minecraft saving its worlds, Logseq pausing its sync), that's the default, and `--any` puts
them back. The prompt says which point was picked before anything changes.

A ZFS snapshot is the quick way back from a recent mistake: zfs-auto-snapshot keeps one every 15 minutes for the last
hour, then hourly, daily, weekly and monthly ones, and the restore copies only what changed, from the local disks. For a
service with a Postgres database, it takes the database from the cluster's snapshot of the same instant.

A restic backup's own ZFS snapshot stays on the host as long as restic keeps the backup, so restoring one usually needs
no download. When it does, the backup is downloaded beside the running services first, so they're only stopped for the
final copy.

It checks the snapshot exists and nothing is backing up or restoring that dataset (a nightly backup due meanwhile waits
for it), and for a service with a Postgres database pulls that database out of the same night's cluster backup (by
starting a throwaway Postgres on a scratch copy). Then it captures the current state (a ZFS snapshot, whose undo command
it prints right away), stops the dataset's services, restores the files in place (deleting files the backup doesn't
have, unless the dataset excludes some paths), loads the database back, and starts again whatever the stop took down. A
dataset that keeps state outside itself declares a `restoreCommand` to put it back, and `restoreUnits` if the services
to stop aren't the dataset's `units`. `restore postgresql` puts back the whole cluster, stopping every service that uses
it meanwhile.

`--undo` works for 31 days: a daily job (`restore-snapshots-prune`) deletes older undo snapshots, since ZFS's own
auto-snapshot cleanup never touches them and each one keeps every block the dataset had at the time.

`nix build .#checks.x86_64-linux.harmony-backups` runs harmony's real backup and restore commands in a VM, against real
ZFS and Postgres and a local restic repository; it's part of `nix flake check`.

## Updating

GitHub automation:

- Dependabot handles GitHub Actions and Nix (`flake.lock`) updates.
- Dependabot PRs are automatically set to auto-merge once required checks pass.
- A PR that moves a Terraform provider's constraint (an `authentik-nix` bump moves Authentik's) gets its
  `<host>-tf/.terraform.lock.hcl` refreshed in the PR by `write-flake`, re-selecting only the providers that no longer
  fit (`.github/scripts/tf-lock`), and `Build Linux hosts` fails while a lock doesn't fit, so the bump and its lock
  merge and deploy together. On Dependabot PRs that push needs the `PAT` secret stored as a Dependabot secret as well;
  `write-flake` runs the flake's code in a job with no secrets and pushes from another that holds the `PAT`, applying
  only changes to `flake.nix`, `flake.lock` and the lock files. `terraform-provider-lock.yml`'s daily PR still picks up
  new provider releases.
- Renovate is kept only for Docker image updates referenced from Nix files.
- qBittorrent is pinned to a MyAnonamouse-approved version (`pinnedVersion` and the `nixpkgs-qbittorrent` input in
  `modules/aspects/my/qbittorrent.nix`), so Dependabot never moves it. When the main nixpkgs ships a newer one, its
  `workarounds.qbittorrent-pin` entry opens a GitHub issue (one per version pair) on the next push to `main`.
- Every workaround for something upstream (a pin, an override, a patch) declares a `workarounds.<name>` entry
  (`modules/workarounds.nix`) saying how to tell it's no longer needed; the Test workflow opens one GitHub issue per
  obsolete workaround after each push to `main`, so an update that makes one unnecessary still merges but doesn't go
  unnoticed.
- A daily workflow (`update-minecraft-mods.yml`) re-resolves harmony's Minecraft mods and opens a PR; mod-only bumps
  auto-merge, Minecraft version upgrades are labelled `minecraft-game-version` and wait for review.
- The Test workflow retries a `nix` command that failed on a transient network error (e.g. Codeberg returning 502/504
  while evaluation clones Doom's packages) with `.github/scripts/retry-transient`; any other failure fails at once. Its
  tests run as `checks.x86_64-linux.retry-transient` in `nix flake check`.

### Update All Dependencies

```console
nix flake update
```

### Update Specific Input

```console
nix flake update <input-name>
```

### Update Minecraft Mods

harmony's Fabric worlds list their mods by Modrinth slug in `modules/aspects/hosts/harmony/minecraft-servers.nix`
(optionally `<slug>.channel = "beta"` or `"alpha"`, and a per-world `gameVersion` pin). Both the mods and each world's
Minecraft version come from the generated `minecraft-mods.lock.json` next to it - never edit that by hand. After adding,
removing or re-channelling a mod (evaluation fails until you do), or to pull updates immediately:

```console
nix run .#update-minecraft-mods
```

An unpinned world moves to the newest Minecraft release that nix-minecraft packages and every one of its mods supports,
and never downgrades. Mark a mod `<slug>.ifAvailable = true` to stop it holding the world back: it's left out (listed
under the world's `skipped` in the lock) while it has no build for that version, and returns on its own once it does.

### Regenerate flake.nix

The `flake.nix` is auto-generated by [flake-file](https://github.com/vic/flake-file). After modifying inputs in
`modules/inputs.nix`:

```console
nix run .#write-flake
```

## Adding New Configuration

### Add a New Service

1. Create `modules/aspects/my/<service>.nix`
2. Define the aspect (with parameters if needed)
3. Include in host's aspect: `modules/aspects/hosts/<hostname>/<hostname>.nix`

### Add a New Host

1. Create `modules/aspects/hosts/<hostname>/<hostname>.nix`
2. Add a NixOS `hardware-configuration.nix` for the host
3. Declare the host in `modules/den.nix`

### Add a New User

1. Create `modules/aspects/users/<username>/<username>.nix`
2. Declare the user in `modules/den.nix` under `den.users.<username>.hosts`, listing the hosts they have an account on

## Documentation

- [Den Documentation](https://denful.github.io/den) - Aspect system patterns and usage
- [Dendritic Template](https://github.com/denful/den/tree/main/templates/dendritic) - Template this repo is based on
- [NixOS Manual](https://nixos.org/manual/nixos/stable/) - NixOS configuration reference
- [Home Manager Manual](https://nix-community.github.io/home-manager/) - Home Manager options

## License

This is a personal configuration repository. Feel free to use it as reference or template for your own configurations.

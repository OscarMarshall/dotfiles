# AGENTS.md

Guidance for AI coding agents (Claude Code, Copilot, Codex, etc.) working in this repository. `CLAUDE.md` is a symlink
to this file.

## Repository Overview

This is a personal NixOS configuration repository for multiple systems. It manages system configuration, services, and
user environments using Nix flakes, Den/Dendritic, and Home Manager.

## Systems

- **harmony**: Home server (x86_64-linux) with media services, Minecraft servers, and more
- **melaan**: Framework laptop (x86_64-linux) running GNOME desktop
- **tensoon**: Framework 13 laptop (x86_64-linux) running the Noctalia/Umbriel Wayland shell, on a disko + LUKS +
  preservation (ephemeral root) disk layout

## Repository Structure

This repository uses a Den-based architecture with flake-parts and import-tree for automatic module discovery.

- **`flake.nix`**: Auto-generated flake file (DO NOT EDIT - regenerated via `nix run .#write-flake`)
- **`modules/`**: Flake-parts modules auto-imported via import-tree
  - **`agenix-rekey.nix`**: Imports `agenix-rekey.flakeModule` for per-host secret rekeying
  - **`den.nix`**: Defines all hosts, and each user once (`den.users.<name>.hosts` names the hosts they're on)
  - **`attribute-record.nix`**: Provides `attributeRecord`, the Den attribute type `dataset` and `virtual-host` use
  - **`dendritic.nix`**: Dendritic flake module configuration
  - **`inputs.nix`**: Common flake input declarations (inputs can be declared in any module)
  - **`namespace.nix`**: Creates the `my` aspects namespace
  - **`git-hooks.nix`**: Pre-commit hooks configuration
  - **`treefmt-nix.nix`**: Code formatting configuration
  - **`vm.nix`**: VM-related flake outputs
  - **`workarounds.nix`**: Declares `workarounds.<name>` (see "Working with Workarounds" below), which the Test workflow
    turns into GitHub issues once a workaround is no longer needed
  - **`aspects/`**: Den aspects organized by category
    - **`defaults.nix`**: Default includes for all hosts/users (host-user routing, home-manager, user creation, etc.);
      forwards `secrets` → `age.secrets` on all platforms, and (via `den.batteries.host-aspects`) projects `homeManager`
      config from a host's aspects onto its users
    - **`hosts/`**: Host-specific aspects (one directory per host)
      - **`harmony/`**: harmony.nix, hardware-configuration.nix
      - **`melaan/`**: melaan.nix, hardware-configuration.nix
      - **`tensoon/`**: tensoon.nix, hardware-configuration.nix, disk.nix (disko layout)
    - **`users/`**: User-specific aspects (one directory per user)
      - **`oscar/`**: oscar.nix, zen-browser.nix
      - **`adelline/`**: adelline.nix
    - **`my/`**: Reusable aspects in the `my` namespace
      - Core: boot.nix, locale.nix, nix.nix, fonts.nix
      - Services: nginx.nix, minecraft-servers.nix, paperless.nix, plex.nix, jellyfin.nix, prowlarr.nix,
        qbittorrent.nix, radarr.nix, sonarr.nix, unpackerr.nix, home-assistant.nix, mousehole.nix, opencloud.nix (trial
        Nextcloud replacement; `virtual-host.oidc.public` gives it a public PKCE client), bookorbit.nix
        (ebook/comic/audiobook reader with Kobo/KOReader sync)
      - Containers: profilarr.nix
      - Desktop: gnome.nix, pipewire.nix, steam.nix, discord.nix, ghostty.nix, nextcloud-client.nix (sync client),
        office.nix (LibreOffice + file-type defaults), umbriel.nix (wlroots/SceneFX compositor), noctalia.nix (Wayland
        shell), noctalia-greeter.nix (greetd greeter)
      - Utilities: auto-upgrade.nix, auto-login.nix
      - Applications: emacs/, git.nix, gpg.nix, ssh-client.nix, ssh-server.nix
      - AI coding agents: claude.nix (Claude Code), opencode.nix (OpenCode), mcp-servers.nix (MCP servers shared via
        `programs.mcp`)
      - Infrastructure: zfs.nix, samba.nix, lm-sensors.nix, networkmanager.nix, secrets.nix, vpn-confinement.nix,
        listen-port.nix (fails evaluation when two services claim the same port), backup.nix (offsite backups - see
        "Working with Offsite Backups" below), disko.nix, preservation.nix (ephemeral root + `/persist` bind mounts),
        yubikey.nix (pcscd for the PIV/age-plugin-yubikey smartcard interface)
      - Remote building: headscale.nix (self-hosted Tailscale coordination server with Authentik login, harmony only),
        headplane.nix (Headscale web UI behind Authentik forward-auth, harmony only), tailscale.nix (joins a host to
        that tailnet via a one-time Authentik login), remote-builder.nix (offloads builds to another tailnet host over
        `nix.buildMachines`, see "Working with the Remote Builder" below)
      - VM: vm.nix, vm-bootable.nix, ci-no-boot.nix
- **`secrets/`**: Directory containing ragenix/agenix-rekey-encrypted secrets (`.age` files). Primitive secrets are
  encrypted to the YubiKey master identity. Do not expose plaintext. Rekeyed OS-level host secrets live in
  `secrets/rekeyed/<hostname>/`; a user's embedded Home Manager secrets live in the separate sibling directory
  `secrets/rekeyed/<hostname>-home-<username>/` (kept separate so agenix-rekey's per-node orphan cleanup doesn't delete
  the other node's secrets). Generated (template) secrets live in `secrets/generated/`.

## Key Technologies

- **Den**: Aspect-oriented configuration system built on flake-parts (https://denful.github.io/den)
- **Dendritic**: Template and tooling for Den-based flakes with flake-file integration
- **flake-parts**: Modular flake framework for composable Nix configurations
- **import-tree**: Automatic module discovery and importing
- **flake-file**: Auto-generates flake.nix from module inputs
- **NixOS**: Declarative Linux distribution for reproducible system configurations
- **Nix Flakes**: Modern Nix package and configuration management with lockfile-based dependency pinning
- **Home Manager**: Manages user-specific configuration (dotfiles, packages, shell, etc.) declaratively
- **ragenix**: Secret management using age encryption (drop-in Rust rewrite of agenix)
- **agenix-rekey**: Extends ragenix with YubiKey master identity, per-host rekeying, and template secret generation
- **Docker/OCI containers**: Several services run in containers for isolation (profilarr, unpackerr, etc.)

## Den Aspects Architecture

Den uses an "aspect-oriented" approach where configuration is composed from reusable aspects:

### Configuration Classes

Each aspect can provide configuration for different targets using these classes:

- **`os`**: OS-level configuration (currently NixOS only)
- **`nixos`**: NixOS-specific configuration only
- **`homeManager`**: Home Manager configuration (cross-platform user environment)

### Host Aspects

Each host has its own aspect (e.g., `den.aspects.harmony`) that declares:

- Which `my.*` aspects to include (services, features, etc.)
- Host-specific NixOS configuration
- Hardware configuration (via `hardware-configuration.nix` for NixOS hosts)

Example: `modules/aspects/hosts/harmony/harmony.nix` includes aspects like nginx, minecraft-servers, qbittorrent, etc.

### User Aspects

Each user has their own aspect (e.g., `den.aspects.oscar`) that declares:

- User display name via `user.description`

Which hosts a user has an account on is declared once, in `modules/den.nix` (`den.users.<name>.hosts`).

- User-specific Home Manager configuration
- Desktop applications (when on graphical hosts via direct `host.graphical` checks)

Example: `modules/aspects/users/oscar/oscar.nix` includes emacs, git config, gpg, ssh-client, etc.

### Reusable Aspects (`my.*`)

The `my` namespace contains reusable aspects for services, applications, and features. These are functions that return
configuration and can accept parameters (e.g., `qbittorrent { administrators = [ "oscar" ]; }`).

### Aspect Routing

Den routes `provides.<name>` keys between users and hosts (the user-to-host half via `den.batteries.mutual-provider`,
included in `defaults.nix`):

- `oscar.provides.harmony` provides user config specific to a host
- `harmony.provides.oscar` provides host config specific to a user

Example: `den.aspects.oscar.provides.tensoon` would hold Oscar's tensoon-only settings. Prefer it over a host-level
include for config that is really the user's (their own secrets, files or accounts): a host's `homeManager` config is
projected onto every user of that host.

### Host Flags

Use direct context flag checks in aspect code (hosted users or standalone homes):

- `lib.optionals (scope.graphical or false) [ ... ]` for graphical-only packages/aspects
- Resolve `scope` from host/home context (e.g. `scope = if host != null then host else home`)

## Important Services

The **harmony** server (x86_64-linux) runs:

- **Media Stack**: Plex, Jellyfin, Radarr, Sonarr, Prowlarr, Autobrr, qui
- **Retro games**: RomM (`my.romm`); `romm-igir.service` (started by hand) sorts ROMs dropped in `igir/inbox/` on its
  Samba share into `library/roms/<platform>/` with Igir, verified against the DATs in `igir/dats/`. rom-converto
  (`ROM_CONVERTO_ENABLED`) converts downloads to a client's requested format, once `download_conversion_enabled` is on
  in RomM's admin "Conversion settings" (its `config.yml`, so not set from Nix)
- **Reading**: BookOrbit (`my.bookorbit`) for ebooks, comics/manga and audiobooks, with Kobo sync, a KOReader plugin and
  OPDS. Its own `comics` dataset (Samba) plus Bookshelf's `books` library read-only; its OIDC settings live in its
  database, so the generated client secret is pasted into its admin UI once
- **Downloads**: native qBittorrent under VPN-Confinement, Mousehole keeping MAM's seen-IP in sync with the same VPN
  egress
- **Minecraft**: Multiple servers via nix-minecraft
- **Files (trial)**: OpenCloud (`my.opencloud`) running alongside Nextcloud on its own hostname, admin-only, to see
  whether it can replace it; shares Collabora Online, which now trusts each WOPI client by name (`alias_groups`)
- **Home Automation**: Home Assistant, with SSO via Authentik's `auth_oidc` integration
- **Reverse Proxy**: nginx with Let's Encrypt SSL certificates
- **Monitoring**: homepage-dashboard
- **File Sharing**: Samba shares
- **Storage**: ZFS pool named "metalminds"
- **Automatic Updates**: Auto-upgrade with reboot capability
- **Infrastructure as Code**: Authentik/\*arr/DNS/Meraki config via Terraform/OpenTofu (terranix), auto-applied on
  switch - see "Working with Terraform/OpenTofu (terranix)" below
- **Offsite Backups**: Restic to Backblaze B2 for every auto-snapshotted ZFS dataset - see "Working with Offsite Backups
  (my.backup)" below

The **melaan** laptop (x86_64-linux) includes:

- **Desktop Environment**: GNOME with Wayland
- **Applications**: Steam, Zen Browser, Ghostty, Krita, Rnote, PrusaSlicer
- **Framework-specific**: Hardware support via nixos-hardware
- **Users**: Oscar and Adelline

The **tensoon** laptop (x86_64-linux) includes:

- **Desktop Environment**: Noctalia (Wayland shell) on Umbriel (wlroots/SceneFX compositor), via a noctalia-greeter
  greetd session
- **Disk**: disko-managed LUKS + btrfs layout with an ephemeral (`tmpfs`) root; `my.preservation` bind-mounts/symlinks
  everything that must survive a reboot from `/persist`. It lists no paths itself: each aspect declares the state it
  owns through the `preserve` attribute (`modules/aspects/my/preserve.nix`), and core OS state comes from
  `defaults.nix`; both LUKS containers can also be unlocked with a FIDO2-enrolled YubiKey (`my.yubikey` provides the
  pcscd smartcard interface)
- **Applications**: Ghostty, Zen Browser, Discord, Steam

## Building and Deploying

This repository uses flake-file/Dendritic which auto-generates `flake.nix`. Changes are applied differently depending on
the system type:

### NixOS Systems (harmony, melaan, tensoon)

1. **Testing configuration**: `sudo nixos-rebuild test --flake .#<system>`
2. **Building configuration**: `nixos-rebuild build --flake .#<system>`, or without `nixos-rebuild`:
   `nix build .#nixosConfigurations.<system>.config.system.build.toplevel`
3. **Switching configuration**: `sudo nixos-rebuild switch --flake .#<system>`

### Updating Dependencies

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
- A daily workflow (`update-minecraft-mods.yml`) re-resolves harmony's Minecraft mods and opens a PR (mod-only bumps
  auto-merge; Minecraft upgrades are labelled `minecraft-game-version` and wait for review).
- **Update Minecraft mods**: `nix run .#update-minecraft-mods` (see "Working with Minecraft Mods" below)
- **Update all inputs**: `nix flake update`
- **Update specific input**: `nix flake update <input-name>`
- **Regenerate flake.nix**: `nix run .#write-flake` (must be run manually after changing inputs in any module)

### Testing VMs

- **Run VM**: `nix run .#vm` (if VM configuration exists)

Note: Build/switch commands typically require appropriate permissions and are run on the target system.

## Validation

- **Syntax check**: `nix flake check` evaluates every flake output and runs the flake's checks (run in CI)
- **Show outputs**: `nix flake show` displays all flake outputs (hosts, homes, packages, etc.)
- **Metadata**: `nix flake metadata` shows input information
- **Build check (NixOS)**: `nixos-rebuild build --flake .#<host>` builds a NixOS configuration
- **Build check (Home)**: `home-manager build --flake .#<home>` builds a home configuration
- **Formatting**: `nix fmt` formats everything (configured via treefmt-nix): nixfmt (strict, 120-column) for Nix files;
  prettier (120-column, prose-wrap always) for everything else. Enforced by pre-commit hooks (installed automatically in
  the dev shell via `nix develop`)

CI builds the Linux hosts (harmony, melaan, tensoon) on Ubuntu.

The Test workflow runs its `nix` commands through `.github/scripts/retry-transient`, which re-runs one only when it
failed on a transient network error (a forge's 5xx/429, DNS, dropped connections) - Doom's packages are fetched at
evaluation time (`experimentalFetchTree`), several from Codeberg, so Cachix can't cover them. Any other failure fails at
once. `nix build .#checks.x86_64-linux.retry-transient` (`.github/scripts/retry-transient-test`, also part of
`nix flake check`) tests it with GNU grep, as CI runs it - run it after changing the script.

## Best Practices

1. **DO NOT EDIT flake.nix**: It's auto-generated by flake-file. Add inputs to `modules/inputs.nix` or other modules,
   then run `nix run .#write-flake` to regenerate.
2. **Secrets**: Never commit plaintext secrets or edit `.age` files directly. Declare secrets with the `secrets` class
   (see "Den Patterns") and follow "Working with Secrets" below.
3. **State Version**: Never change `system.stateVersion` or `home.stateVersion` unless you understand the implications
   (see NixOS documentation).
4. **Declarative Configuration**: All system configuration should be in Nix files; avoid imperative changes.
5. **Flake Lock**: `flake.lock` pins dependency versions. Dependabot can update it automatically, or update manually
   with `nix flake update`.
6. **Aspect Organization**:
   - Put host-specific config in `modules/aspects/hosts/<hostname>/`
   - Put user-specific config in `modules/aspects/users/<username>/`
   - Put reusable config in `modules/aspects/my/`
   - Use direct host checks (`host.graphical`) for conditional config
7. **Input Management**: Declare flake inputs close to their usage in module files, not centralized in one place.
8. **Module Discovery**: Files in `modules/` are auto-imported via import-tree; no manual imports needed.
9. **Parametric Aspects**: Use functions for configurable aspects (e.g., `qbittorrent { administrators = [...]; }`)
10. **Den Documentation**: When working with aspects, refer to https://denful.github.io/den for patterns and examples.

## Security Considerations

- SSL/TLS is handled by nginx with Let's Encrypt certificates (ACME)
- VPN-Confinement protects qBittorrent traffic
- Firewall is enabled with specific port allowances per service
- OpenSSH is enabled for remote access on harmony
- Each aspect defines its own security requirements (firewall rules, user groups, etc.)

## Common Patterns

### Den Patterns

- **Aspect definition**: `den.aspects.<name> = { includes = [...]; os = {...}; nixos = {...}; homeManager = {...}; }`
- **`user.description`**: Set `user.description = "Full Name"` in user aspects instead of repeating in `os`/`nixos` user
  configs
- **Parametric aspects**: `my.<name> = params: { ... }` for configurable aspects, used as
  `includes = [ (my.<name> { param = value; }) ];`. Use `{ host, lib, ... }:` as the aspect function signature when you
  need conditional logic based on host properties (`host.graphical`, etc.)
- **Host routing**: Use `<host>.provides.<user>` and `<user>.provides.<host>` for bidirectional config
- **Conditional config**: Use `lib.optionals (host.<flag> or false) [ ... ]` / `lib.mkIf` for conditional config
- **Taking parameters**: Declare the context arguments an aspect needs in its function signature (`{ host, ... }:`,
  `{ host, user, ... }:`). `den.lib.take.*` and `den.lib.parametric` are deprecated pass-throughs since Den 0.12
- **Attributes**: Data one aspect produces for others to consume (not class config) is a Den attribute: declare
  `den.attributes.<name>` with a `description` and a `type` (one entry's type, not the list's; `attributeRecord` from
  `modules/attribute-record.nix` for records whose readers test optional fields with `?`), emit it as an aspect key
  (`virtual-host = { ... };`), read it as a class-module argument (`{ virtual-host, ... }:`). A user-scope value reaches
  the host only through `den.batteries.user-attributes`, which `defaults.nix` sets up for `preserve` alone: add a new
  attribute to that `attributes` list if user aspects emit it, or it never reaches the host (no error). "Quirks" is the
  old name; `den.quirks` is an alias
- **`secrets` class**: Use in host/user/service aspects to declare secrets — preferred over setting `age.secrets`
  directly. Forwarded into `age.secrets` on all platforms (NixOS, Home Manager) by `defaults.nix`. Example:
  `secrets.my-secret.rekeyFile = ../../../secrets/my-secret.age;`
- **`nixosSecrets` class**: Use in user/host aspects for NixOS-only secrets (e.g. hashed passwords). Forwarded only into
  `nixos.age.secrets` by `defaults.nix`, never to Home Manager. Use `secrets` in all other cases; only reach for
  `nixosSecrets` when the secret must be excluded from non-NixOS hosts. Requires `age.rekey.hostPubkey` set on each
  NixOS host that uses it.

### Configuration Patterns

- **Ports**: `my.listen-port` (on every host) fails evaluation when two services claim the same port. It reads
  `virtual-host` ports proxied on loopback (not ones with an `upstreamHost`, like a VPN namespace's), `port-forward`
  ports and `listen-port` entries. A service that listens on ports no `virtual-host` names (an internal API, a metrics
  server, a range of defaults) emits `listen-port` entries for them, as authentik.nix and opencloud.nix do: the check
  only knows declared ports, and a clash otherwise shows up as one service crash-looping after a reboot
- **Failed units**: on harmony, every service that ends up `failed` posts "<host>: <unit> failed (<result>)" to Discord
  (`notify-failure@`, in beszel.nix, through a host-wide `OnFailure=` drop-in), since Beszel has no alert for failed
  services. harmony also gives up on a unit after 30 starts in 30 minutes (harmony.nix), so a crash loop ends as
  `failed` and is reported instead of retrying silently forever; a unit started more often than that on purpose (by a
  fast timer, like `qbittorrent-portforward`) sets `unitConfig.StartLimitIntervalSec = 0;`
- **File paths**: Use `/metalminds/` prefix for the ZFS storage pool on harmony
- **Service state lives on `metalminds`**: every service on harmony keeps its state in its own `dataset` (so it gets ZFS
  snapshots and can be backed up), never on the root disk, which is plain ext4 with no snapshots or backup. The only
  exception is state that can be regenerated (caches, Nix-generated config, logs, Redis queues, ACME certificates).
  Point the service's data directory option at `/metalminds/<dataset>`; for a service that stores absolute paths to its
  own data (Plex), set `bindTo = "<old dir>";` on the dataset instead, which bind-mounts it at the old path inside its
  `units` only (so a path systemd itself uses for the service, like `PIDFile`, must be the dataset's real one). A folder
  of regenerable cache inside a dataset (thumbnails, transcodes, cover art) goes in its `cache` list: kept on the root
  disk under `/var/cache/zfs-datasets/`, out of snapshots and backups, and bind-mounted back into its `units` (a
  container mounts it as a volume itself). A database in the shared Postgres (whose cluster is itself the `postgresql`
  dataset) is named on the service's dataset with `postgres = "<database>";`, so its restore brings the database back
  with the files. A service running as a non-root user sets `user`/`group` on its dataset, so a recreated dataset is
  writable too; add `groupWritable = true;` only when other users write into it through the group (a Samba share,
  `torrents`), never for an app's own state (it would open its databases and API keys to the group). Moving an existing
  service: set `migrateFrom = "<old dir>";` on its dataset for a one-time copy before its `units` start, merge the PR
  right after deploying it (a switch to a configuration without it would run the service from the old directory again),
  check the service runs from the dataset, then delete the old directory by hand and remove `migrateFrom` (left in, it
  would copy the stale directory again if the dataset were ever recreated while that directory still existed)
- **ZFS auto-snapshots**: every dataset gets them by default; opt out with `autoSnapshot = false;` on its `dataset`
  record, only for large datasets of downloadable, non-personal data (videos, music, books...). It also turns off the
  dataset's offsite backup (see "Working with Offsite Backups" below). zfs.nix's `zfs-auto-snapshot-properties` service
  sets `com.sun:auto-snapshot=true` (zfstools only snapshots datasets with it) and `zfs inherit`s it away on opted-out
  datasets, at boot and whenever its script changes - so never set it by hand on harmony. Opting out doesn't delete
  existing snapshots (zfstools stops pruning them), so destroy those by hand. It's deliberately not in the
  `zfs-dataset-*` services: consumers require those, so changing them restarts every service on the dataset
- **Primitive secret paths**: Use relative paths pointing to `secrets/`: `../../../secrets/filename.age` (adjust for
  depth). These are encrypted to the YubiKey. Add `intermediary = true` only if the secret is exclusively used by
  generators.
- **Service aspects**: Each service aspect defines its own:
  - NixOS service configuration
  - Firewall rules (if network-exposed)
  - nginx virtual host (if web-accessible)
  - User groups (if requiring special permissions)
  - Secrets (if needed)
- **VPN-Confinement pattern**: `my.vpn-confinement` provides service opt-in via `vpn-confinement._.service "<name>"`;
  service aspects (e.g. qBittorrent) declare their own `vpnNamespaces` config.
- **Container aspects**: Docker containers defined with `virtualisation.oci-containers.containers.<name>`
- **Desktop aspects**: Gate graphical config with checks derived from host/home context

### Module Structure

- **Host aspects**: Located in `modules/aspects/hosts/<hostname>/<hostname>.nix`
- **User aspects**: Located in `modules/aspects/users/<username>/<username>.nix`
- **Reusable aspects**: Located in `modules/aspects/my/<aspect-name>.nix`
- **Multi-file aspects**: Can use directories (e.g., `my/emacs/emacs.nix` with supporting files)
- **Hardware config**: NixOS hosts include `hardware-configuration.nix` alongside the main aspect file

## Capabilities and Limitations for AI Agents

### Available Capabilities

- **`nix`**: When `nix` is available in your environment, you can use it to:
  - Evaluate flake outputs: `nix flake show`, `nix flake metadata`
  - Check configuration syntax and evaluate expressions: `nix eval`
  - Build derivations to validate configuration: `nix build .#<output>`
  - Run flake apps: `nix run .#<app>` (note: `nix run .#write-flake` regenerates flake.nix)
  - The `oscarmarshall` and `nix-community` Cachix caches are configured for read-only access
- **`gh` and GitHub git operations**: Use the **GH CLI** item in the "Claude Code" Proton Pass vault
  (`pass://Claude Code/GH CLI/API Key`) for every `gh` command, and for git commands that talk to GitHub (git signs in
  through `gh`). `claude-pass gh …` and `claude-pass git -C <repo> …` use this token (`my.claude`'s wrapper). Don't use
  the GitHub MCP Server token for `gh`. It lacks the Workflows permission, so GitHub refuses pushes that touch
  `.github/workflows/`.

### Limitations

- Cannot execute `nixos-rebuild`, or `home-manager` commands (requires target system access)
- Cannot test actual service functionality (no runtime environment)
- Cannot decrypt or modify ragenix secrets
- Cannot access the actual systems (harmony, melaan, tensoon)
- Focus on configuration file correctness, Den aspect patterns, and NixOS best practices
- When making changes to flake inputs in modules, regenerate flake.nix with `nix run .#write-flake`

## Working with This Repository

### Adding a New Service

1. Create a new aspect in `modules/aspects/my/<service-name>.nix`
2. Define the aspect as a function if it needs parameters
3. Include service configuration, firewall rules, nginx config (if needed)
4. Add the aspect to the relevant host's `includes` list in `modules/aspects/hosts/<hostname>/<hostname>.nix`

### Adding a New Host

1. Create directory `modules/aspects/hosts/<hostname>/`
2. Add `<hostname>.nix` with aspect definition and includes
3. Add `hardware-configuration.nix` (usually copied from target system)
4. Add host declaration in `modules/den.nix`

### Adding a New User

1. Create directory `modules/aspects/users/<username>/`
2. Add `<username>.nix` with user aspect definition
3. Declare the user in `modules/den.nix` under `den.users.<username>.hosts`, listing the hosts they have an account on

### Modifying Flake Inputs

1. Edit `modules/inputs.nix` or add inputs to specific modules
2. Note in commit that `nix run .#write-flake` needs to be run
3. The flake.nix will be auto-regenerated when the command is run

### Understanding Aspect Context

Den aspects receive context parameters like:

- `host`: Host information (hostName, architecture, users)
- `user`: User information (userName, aspect name)
- `home`: Home configuration (stateVersion)

An aspect receives them by naming them in its function signature (`{ host, user, ... }:`); one that names a parameter
its context doesn't provide simply doesn't apply there.

### Working with Secrets (agenix-rekey)

The `nix develop` shell provides the `agenix` CLI tool from agenix-rekey (automatically activated by direnv via the
`.envrc` in the repo root). The `agenix` script is the single tool needed to add/update/generate/rekey secrets.

> **Note**: Creating/editing primitive secrets and running `agenix rekey` require physical access to the YubiKey and
> must be performed by a human. Anyone can run `agenix generate`, but generators that read primitive secrets (their
> `dependencies`) also need the YubiKey.

**Creating or editing a primitive secret (human only):**

```bash
agenix edit secrets/<name>.age
```

**Adding a new primitive secret:**

1. Add a `secrets.<name>` entry with `rekeyFile` (and `intermediary = true` if it is only used by generators) in the
   relevant aspect.
2. **Human step**: Run `agenix edit secrets/<name>.age` to encrypt the value.

**Adding a new template/generated secret:**

1. Define a `generator` block in the relevant `secrets.<name>` entry (see existing aspects for examples).
2. Run `agenix generate && git add secrets/generated/` to produce the template secret in `secrets/generated/` (needs the
   YubiKey if the generator has `dependencies`).

**Rekeying after adding a host or changing secrets (human only):**

```bash
agenix rekey -a
git add -A secrets/rekeyed/
```

Each host that consumes rekeyed secrets must declare `age.rekey.hostPubkey` in its host aspect.

### Working with Terraform/OpenTofu (terranix)

Some live services aren't configured through Nix directly, but through their own APIs - Authentik SSO clients, \*arr app
wiring, DNS records, the Meraki router. These are managed as Terraform/OpenTofu config generated from Nix via
[terranix](https://terranix.org) (`modules/terranix.nix`). Any aspect can contribute resources by declaring a `terranix`
field, merged per-host the same way `nixos`/`homeManager` are.

Every public DNS record for a host is a CNAME to its `dynamic-ipv4-record` (`modules/den.nix`), an IPv4-only A record
the host keeps pointed at its public IPv4 itself with its `dynamic-ipv4-record` service (`modules/aspects/my/dns.nix`);
Terraform doesn't manage that one. Not a CNAME to the Meraki's dynamic-DNS name: that also resolves to the router's own
IPv6 address, where nothing serves HTTPS (port forwarding is IPv4-only), and clients that don't fall back to IPv4 failed
there.

Each host that uses this gets its own `nix run .#<host>-tf*` commands (currently only `harmony-tf`) - `.plan`,
`.destroy`, `nix develop .#<host>-tf` for a shell with `opentofu`, `nix build .#<host>-tf.config` to inspect the
generated `config.tf.json`. The bare `nix run .#<host>-tf` (no suffix) **applies**.

**The `nix run .#<host>-tf*` commands only work when run as root on the host itself** (e.g.
`sudo nix run .#harmony-tf.plan` on harmony, never from a dev laptop or CI) - the wrapper's working directory
(`/run/<host>-tf-cli`), plugin cache, state and decrypted secrets are all root-owned. Both Terraform state and the
decrypted secrets are host-local, not repo- or YubiKey-backed -

- **State**: lives on the host's own ZFS dataset (`backend.local.path` in `modules/terranix.nix`), not committed to git.
  Moving it requires a one-time `tofu init -migrate-state`, done by hand.
- **Secrets**: a `settings.terraform`-flagged secret (see that convention documented at the top of
  `modules/terranix.nix`) is deployed to `/run/agenix/<name>` by the host's own agenix activation like any other secret
  (so it can't be `intermediary` - an assertion enforces that), and the wrapper and apply service read each one into its
  env var - no YubiKey needed there. AI agents running these commands only have this available when working directly on
  the host (e.g. over SSH); anywhere else the wrapper stops at the first secret it can't read.

**Automated apply**: `harmony-tf-apply.service` (a systemd oneshot, `wantedBy multi-user.target` + `restartTriggers` on
the generated config and lock file) plans and applies automatically whenever a `nixos-rebuild switch` changes anything
Terraform-relevant - manual `nix run .#harmony-tf` is normally only needed to preview a change or investigate a failure.
It never auto-applies a plan containing a destroy action (checked via `tofu show -json | jq`); that fails the service
instead, surfaced as a Discord message (see "Failed units" below), not through a blocked `nixos-rebuild switch` (the
trigger is decoupled and non-blocking).

### Working with Offsite Backups (my.backup)

Every ZFS dataset is backed up offsite unless it's opted out of auto-snapshots (`autoSnapshot = false;`, for large
downloadable non-personal data - see "ZFS auto-snapshots" above): one rule decides both, so the two lists can't drift.
Backups read a ZFS snapshot, not the live files: each night `restic-backups-daily.service` snapshots every backed-up
dataset as `@restic-<unix time>` in one `zfs snapshot` per pool (so at one instant), each job sees its snapshot
read-only at the dataset's own path (`BindReadOnlyPaths` through `/run/restic-zfs-snapshot/nightly/<job>`) and tags its
restic snapshot with that name. The snapshots stay after the run (only their automounts go), so a restore of that backup
needs no download: `restore-snapshots-prune` deletes one once restic no longer has a backup of its dataset with its tag
(forgotten by `pruneOpts`, or never finished), and only once it's a day old by the time in its name. Runs share no
state: each has its own snapshots and directory, so the nightly run and any `backup <job>` run side by side. Only the
snapshot step itself is one at a time (`/run/restic-zfs-snapshot/snapshot.lock`, so two runs' prepare/cleanup hooks
never interleave and each run's name is a different second); per-dataset locks in `/run/restic-zfs-snapshot/locks/`
(held shared by a backup, exclusively by a restore) keep backups and restores of one dataset apart, and every restic
command waits up to 2 hours (`--retry-lock`) for `maintenance`'s exclusive repository lock. A database or file copied
mid-write can't restore torn, so there's no dump or SQLite copy step: SQLite and the Postgres cluster (the `postgresql`
dataset, backed up whole) recover from a snapshot as after a power cut. `backup` on a `dataset` record only carries
settings - restic job options like romm.nix's `backup.exclude`, `backupPrepareCommand`/`backupCleanupCommand` (run just
before and after the snapshot, e.g. minecraft-servers.nix's world quiescing, or logseq-server.nix stopping its sync
worker; a dataset whose prepare step fails isn't snapshotted, so its job fails), and `restoreCommand`/`restoreUnits` -
as an attribute set or a `{ config, pkgs, ... }: {...}` function for pkgs-derived ones; `backup = true/false` and the
old `sqlite` field fail evaluation, and so does a dataset nested inside another (its parent's snapshot wouldn't hold
it). A dataset whose service keeps its Postgres database in the shared cluster sets `postgres = "<database>";`: its
restore puts that database back from the cluster backup with the same `restic-<time>` tag, and evaluation fails if the
database isn't owned by a same-named role (`ensureDBOwnership`) or the cluster's directory isn't a backed-up dataset.
See the shape documented at the top of `modules/aspects/my/zfs.nix`. `my.backup` (`modules/aspects/my/backup.nix`)
collects every such dataset on a host into a `services.restic.backups` job against a Backblaze B2 bucket, which it also
declares via the `b2` terranix provider (30-day Object Lock retention - see that file's own comments for why the restic
prune policy has to cover at least that window).

Two credentials, not one: an account-level B2 key (shared across every host - `accountApplicationKeyId`, a plain `let`
constant in `backup.nix` itself, not a per-host parameter) authenticates the Terraform provider that creates buckets; a
second, bucket-scoped key (`applicationKeyId`, a genuine per-host `my.backup` parameter, secret named
`backup-b2-application-key-<hostname>`) is what restic uses day to day. Both key _IDs_ are plain Nix values, not
secrets - Backblaze documents them as non-sensitive - only the keys themselves are.

**Bootstrap order for a new host** (the bucket-scoped key genuinely can't exist before its bucket does):

1. Wire in `(backup { bucket = "<name>"; })` with no `applicationKeyId` yet - it defaults to `null`, under which
   `my.backup` schedules no restic jobs at all (verify with
   `nix eval .#nixosConfigurations.<host>.config.services.restic.backups`) and doesn't even declare the `backup-b2-env`
   secret, so there's nothing for a stray `agenix generate` to generate wrong in the meantime.
2. **Human step**: create the account-level B2 key, if one doesn't already exist for this Backblaze account (no bucket
   restriction - it needs to be able to create one), set `accountApplicationKeyId` in `backup.nix`,
   `agenix edit secrets/b2-application-key.age` with it, `agenix rekey -a`. Only needed once ever, not per host.
3. `sudo nix run .#<host>-tf` (on the host itself - see "Working with Terraform/OpenTofu" above) to create the bucket.
4. **Human step**: create the bucket-scoped B2 key against the now-existing bucket,
   `agenix edit secrets/backup-b2-application-key-<hostname>.age` with it, `agenix rekey -a`.
5. Set `applicationKeyId` for real, rebuild. `nix eval` the same `services.restic.backups` path again to confirm the
   jobs now exist before considering this done.

AI agents can verify every step above with `nix eval`/`nix build` except the two marked human steps (creating the B2
keys, `agenix edit`, `agenix rekey` - all require the YubiKey, per "Working with Secrets" above) and confirming an
actual backup run succeeded (`journalctl -u restic-backups-<dataset>.service` on the host, over SSH - not available to
agents without direct host access).

**Backing up now**: `my.backup` also puts one `backup` command on the host (`backup` alone lists the jobs,
`backup --all` starts the nightly run now and follows it, and fish completes the names), and `backup <job>` runs any job
(datasets and `jobs` alike): a dataset job runs in a transient `backup-<job>-<time>-<pid>` unit of its own, which takes
its own `@restic-<time>` snapshot (a `postgres` dataset's together with the cluster's, backing up both), uploads each
from a private mount namespace (`unshare`) with the snapshot bind-mounted at the dataset's path - not through the
nightly job's unit - keeping the snapshots, like the nightly run; it follows that unit's journal and exits non-zero if
the backup fails. Those uploads set `RESTIC_PROGRESS_FPS=0.2`, so restic prints progress every 5 seconds although it's
not on a terminal, each line prefixed with its job (the nightly jobs don't, so their logs stay short). `backup` follows
the journal through `backup-follow`, which reads to the end after the unit finishes: killing the follower straight away
lost the run's last lines. It runs alongside the nightly backup or another `backup <job>`, and refuses only while one of
its datasets is being restored. Ctrl-C stops only the watching: the backup carries on. A `jobs` entry (no dataset) just
starts its own `restic-backups-<job>.service`.

**Restoring**: `my.backup` puts one `restore` command on the host (`restore` alone lists the backed-up datasets; fish
completes them, then `--undo` and the dataset's ZFS snapshots), for every backed-up dataset
(`restore <dataset> [--any | --backup] [<time> | latest | <restic-id> | @<zfs-snapshot>]`. With no point it lists the
dataset's restore points, oldest first, and restores nothing: its local ZFS snapshots (`snapshot`), its backups' kept
`@restic-*` snapshots (`backup`) and restic backups whose snapshot is gone from the host (`download`), leaving out undo
snapshots and, for a `postgres` dataset, any point without the cluster's snapshot from the same transaction or backup
with the same tag. A time (anything `date -d` reads, several words allowed) or `latest` picks the newest point at or
before it - `--backup` from the backups only, the default for a dataset with a `backupPrepareCommand` (`--any` puts the
plain snapshots back); a hex word the repository knows is a restic ID. Whatever is picked is pinned to its exact name or
ID before anything changes, so a failed restore's "try again" line can't be redirected by a later backup of the
half-restored state. `restore <dataset> @<zfs-snapshot>` restores from one of the dataset's own ZFS snapshots instead -
zfs-auto-snapshot's, every 15 minutes for the last hour - copying it back with `rsync --delete` so later snapshots
survive, and for a `postgres` dataset dumping the database from a clone of the cluster's snapshot of the same name,
refused unless both have the same `createtxg` (zfs-auto-snapshot takes them all in one transaction), and refused for a
dataset with a `restoreCommand`; `restore <dataset> --undo` rolls back to the newest `@pre-restore-*` ZFS snapshot -
deleting every snapshot of the dataset taken since - then deletes that one too, so a second `--undo` takes back the
restore before it). `restore-snapshots-prune.service` (daily) deletes `@pre-restore-*` snapshots older than `undoDays`
(31, matching restic's `--keep-within`), and `@restic-*` ones restic has no backup of (see above; if the repository
can't be read, it keeps them all): zfs-auto-snapshot only prunes its own `zfs-auto-snap_*` names. A restic restore whose
backup's `@restic-<time>` snapshot is still on the host (with the cluster's, for a `postgres` dataset) restores from
that instead, as `@<zfs-snapshot>` does; otherwise it downloads the backup into a scratch dataset
(`<pool>/restore-scratch-<dataset>-files-*`) while the services still run, and after stopping them copies it over with
rsync (excluded paths kept as they are), so they're down for the copy, not the download - or restores in place, as
below, when the pool hasn't room for the copy. Before stopping anything it checks the snapshot exists (for a `postgres`
dataset, also the cluster backup with the same tag) and takes its dataset's lock exclusively (a `postgres` dataset's,
the cluster's too), refusing while a backup or another restore of it is running; a nightly run due meanwhile waits, then
backs up the restored dataset. A `postgres` dataset's database is extracted first, while the service still runs: the
cluster backup is restored into a scratch dataset (`<pool>/restore-scratch-*`, or for `--undo` a clone of the cluster
snapshot taken with the undo snapshot), `pg-extract-db` starts a throwaway Postgres on it (no network port, own socket
directory, recovering as after a power cut) and dumps that one database. It then runs the dataset's
`backupPrepareCommand` (best effort), takes the undo snapshot (a `postgres` dataset's together with
`<cluster>@pre-restore-<dataset>-<time>`) and runs `backupCleanupCommand`, stops `restoreUnits` (default: the dataset's
`units`; a bare name means `.service`, a suffixed one like `nextcloud-cron.timer` is kept), restores (in place: with
`restic restore <id>:<dataset> --target <dataset>` (with `--delete`, so files the snapshot lacks go - a Postgres cluster
with newer files left in it would be corrupt - unless the dataset has an `exclude`, whose paths are in no snapshot)),
runs `restoreCommand` then `backupCleanupCommand`, drops, recreates and loads a `postgres` dataset's database (so tables
from later migrations don't survive), and starts again whatever the stop took down that was running: the units and what
depends on them (stopping Postgres for `restore postgresql` stops every service using it). Both hook fields are stripped
before the options reach restic. Agents can build the scripts (`nix build` on `environment.systemPackages`, which runs
shellcheck) but not run one on the host: that needs root there. `nix build .#checks.x86_64-linux.harmony-backups`
(`modules/aspects/hosts/harmony/backup-test.nix`, also part of `nix flake check`) runs harmony's real
`backup paperless`, `restore paperless` and `restore postgresql` in a VM against real ZFS and Postgres, with a local
restic repository for B2, and harmony's real nightly script over every harmony dataset - run it after changing
backup.nix.

### Working with Minecraft Mods

harmony's Fabric worlds (`modules/aspects/hosts/harmony/minecraft-servers.nix`) declare `mods` by Modrinth slug, with an
optional per-mod `channel` (`"release"` default, `"beta"`, `"alpha"`) and an optional per-world `gameVersion` pin.
`my.minecraft-servers` takes **both** the Fabric server package and the `mods` symlink from
`modules/aspects/hosts/harmony/minecraft-mods.lock.json`, never from `fabricServers.fabric` (latest) - so a
nix-minecraft bump can't move a world onto a Minecraft version its mods don't support (what crash-looped `vanilla` after
#896).

- The lock is generated by `nix run .#update-minecraft-mods` (`modules/aspects/my/minecraft-servers/update-mods.py`) -
  never edit it by hand. Evaluation fails with a "run the updater" message whenever a world's mod names, channels or pin
  disagree with the lock, so rerun it after any `mods`/`gameVersion` change.
- An unpinned world resolves to the newest Minecraft release that nix-minecraft packages AND every mod supports, and the
  updater refuses to downgrade a world rather than silently doing so.
- A mod marked `<slug>.ifAvailable = true` never takes part in choosing that version: the updater picks it from the
  other mods, then keeps the `ifAvailable` mod only if it and its dependencies have a build there. Otherwise it's
  recorded in the world's `skipped` lock entry (so evaluation still knows the lock is current) and comes back on a later
  run once a build appears. Pinned worlds skip such a mod instead of failing.
- Every managed world runs nix-minecraft's own JDK for its version (`vanillaServers.<version>.java`), not nixpkgs'
  ambient `jre_headless`.
- `nix build .#checks.x86_64-linux.update-minecraft-mods` runs the updater's tests against a fake Modrinth (also part of
  `nix flake check`).
- AI agents can run the updater and verify with
  `nix build .#nixosConfigurations.harmony.config.services.minecraft-servers.servers.<world>.{symlinks.mods,package}`;
  whether the server actually starts is only visible on harmony (`logs/latest.log` in the world's directory).

### Working with Workarounds

Anything that exists only because something upstream is broken, missing or not yet allowed - a pinned package, a package
override, a patch, a copy of a unit upstream doesn't ship yet - gets a `workarounds.<name>` entry next to it (any module
file can set one; the option is declared in `modules/workarounds.nix`, which documents the shape). Its `body` says what
to remove, and it sets at least one condition for "no longer needed" (evaluation fails otherwise):

- `obsolete`: a boolean decided at evaluation (a version comparison, `options ? <name>` for an option that now exists).
  Read upstream values from `inputs.nixpkgs.legacyPackages.x86_64-linux`, not a host's `pkgs`. To see what an upstream
  NixOS module does on its own, take the `stockNixos` module argument: `stockNixos [ <modules> ]` is the `config` of a
  bare NixOS system with just those modules (podman.nix and home-assistant.nix use it).
- `obsoleteIfCached`: a package that becomes obsolete once cache.nixos.org has it, i.e. Hydra builds it again. Pass the
  unpatched `inputs.nixpkgs.legacyPackages.x86_64-linux.<package>` so its store path is the one Hydra builds; costs one
  HTTP request, never a build. Use this for "nixpkgs' own build of X is broken".
- `obsoleteIfBuilds`: a derivation that builds only once the workaround isn't needed (e.g. emacs.nix runs
  clojure-ts-mode against the stock tree-sitter-clojure grammar). CI builds it on every push to `main`, so keep it
  cheap.
- `obsoleteIfClosed`: upstream issues or PRs (`github:<owner>/<repo>#<n>`, `gitlab:<host>/<project path>#<n>`) for a
  runtime bug no build can see; obsolete once all of them are closed. Closed isn't released, so the `body` should say to
  check the fix reached the version in use. An API error counts as not closed.

The Test workflow's `workarounds` job (`Report obsolete workarounds`, push to `main` only) reads
`nix eval --json .#workarounds.report` and opens one issue per obsolete workaround, titled `title` (default
`Workaround no longer needed: <name>`). It skips any title an open or closed issue already has, so closing an issue
acknowledges it for good; put a version in the title (as `qbittorrent-pin` does) to be asked again when it changes.
Obsolete workarounds never fail a check: a required check that fails once upstream catches up would block every
Dependabot bump until someone removes the workaround.

AI agents can verify an entry with `nix eval --json .#workarounds.report` and `nix build .#workarounds.builds.<name>`
(which should fail while the workaround is still needed), and an `obsoleteIfClosed` ref's state with
`claude-pass gh api repos/<owner>/<repo>/issues/<n> --jq .state`. Before adding one, check the workaround is still
needed at all: several found in this repo turned out to be fixed upstream already, and were deleted instead.

### Working with the Remote Builder (my.headscale/my.tailscale/my.remote-builder)

harmony (32 threads, 125GiB RAM) is a `nix.buildMachines` entry for melaan/tensoon (`my.remote-builder` on each,
`protocol = "ssh-ng"`), reachable from anywhere via a self-hosted Headscale coordination server on harmony
(`my.headscale`) instead of exposing sshd to the WAN - every host joins that tailnet with `my.tailscale`, and MagicDNS
gives harmony a stable name (`harmony.ts.silverlight.nexus`) any tailnet member, including root (the actual nix-daemon
connecting, not the interactive user), can resolve.

- `remote-builder-harmony-ssh-key` - a generated agenix secret (`secrets/generated/`), root-readable (the nix-daemon
  opens this connection, not oscar interactively). Its generator also writes the public half to
  `secrets/generated/remote-builder-harmony-ssh-key.pub`, which `harmony.nix` reads into an `authorizedKeys` entry
  forced to `nix-daemon --stdio` only - it MUST be that, not `nix-store --serve`, to match the `ssh-ng` protocol; the
  two speak incompatible handshakes. It uses a custom script rather than agenix-rekey's built-in `ssh-ed25519`
  generator, whose per-host key comment would make melaan's and tensoon's definitions of the one shared file differ.
  **Joining the tailnet** goes through Authentik: `headscale.nix` configures Headscale's native OIDC against an
  admin-only Authentik app (`virtual-host.oidc`, client ID `headscale`, generated `headscale-oidc-client-secret`). On a
  new install, `sudo tailscale up --login-server=https://headscale.harmony.silverlight.nexus --accept-dns` prints a URL;
  signing in there registers the node to that Authentik user. That's a one-time step: `/var/lib/tailscale` is preserved
  (including on tensoon's ephemeral root), so tailscaled reconnects on its own after that.
  `only_start_if_oidc_is_available = false` keeps Headscale up while Authentik isn't, so only new browser logins depend
  on it. Headscale names OIDC users separately from CLI-made ones (its unique index on `name` only covers users without
  a `provider_identifier`), so an Authentik login creates its own user even when a CLI user of the same name exists.

**Direct connections and SSH aliases**: `my.tailscale` pins tailscaled to UDP 41641, opens it in each host's firewall
and requests a `port-forward` for it (applied only on harmony's Meraki), so a peer behind hard NAT (`tailscale netcheck`
reports `MappingVariesByDestIP: true`) can still reach harmony directly; without it every packet went through a DERP
relay (`tailscale ping harmony` says which path it took). `my.ssh-client`'s per-host `ssh <host>` aliases point at
`<host>.ts.<domain>` rather than a LAN IP, so they work off the LAN too.

harmony is the exception: it hosts Headscale, so `headscale-self-join` (`headscale.nix`) creates the CLI `oscar` user if
missing, mints a single-use 5-minute preauth key, and runs `tailscale up` with it whenever tailscaled reports
`NeedsLogin` - no human step.

**Headplane** (`headplane.nix`, `headplane.harmony.silverlight.nexus`) is the web UI: `protected` Authentik
forward-auth, with Headplane's `proxy_auth` trusting the `X-authentik-*` headers nginx sets (loopback only). Headscale's
own config is read-only there (it's in the Nix store); nodes, users, keys and the policy are editable. Its Headscale API
key is minted on harmony by `headplane-api-key` (a 10-year key in `/var/lib/headplane-api-key/api-key`, replaced and the
old one expired once it's revoked, expired or within 30 days of expiry), so there's no manual key to manage.

**Bootstrap order for a new builder relationship**:

1. **Human step**: `agenix rekey -a` (YubiKey, per "Working with Secrets" above) for the generated secrets.
2. `nixos-rebuild switch` on harmony; its terranix service applies the new Authentik apps on its own (the plan only adds
   resources). harmony then joins its own tailnet with no human step.
3. Rebuild melaan/tensoon, then on each: `sudo tailscale up --login-server=… --accept-dns` and sign in through
   Authentik.

AI agents can verify the Nix wiring with `nix build .#nixosConfigurations.<host>.config.system.build.toplevel --dry-run`
(fails only on secrets not being rekeyed yet, until step 1 above) and can run `agenix generate`, but cannot rekey, run
any command on harmony's live `headscale`/`tailscale` state, or sign in through Authentik.

**GitHub Actions** (`.github/workflows/test.yml`'s `build-linux` job) joins the tailnet per-run instead of having a
standing host config: a `tailscale/github-action` step before `samueldr/lix-gha-installer-action`, then a
`builders = ssh-ng://...` line in that same step's `extra_nix_config`. Two secrets live in GitHub's own secret store
instead of agenix - `REMOTE_BUILDER_CI_SSH_KEY` (a second dedicated keypair, separate from the one melaan/tensoon share,
so it's independently revocable) and `TAILSCALE_CI_AUTHKEY` (a reusable, **ephemeral** Headscale preauth key -
`--ephemeral` so each run's tailnet node self-removes on disconnect instead of piling up in `headscale nodes list`).
Both are standing credentials with real build access to harmony, readable by any workflow run with secrets access -
GitHub already redacts them to empty strings on a fork PR's plain `pull_request` run (not `pull_request_target`), the
same protection `secrets.CACHIX_AUTH_TOKEN` already relies on in this same workflow, so this doesn't change the trust
model, just extends it. AI agents can validate the workflow YAML itself (`actionlint`) but cannot create the GitHub
secrets, mint the Headscale preauth key, or observe a real CI run using the builder.

## Documentation Update Policy

Whenever making changes that affect documented behaviour (secrets architecture, adding hosts/users/services, changing
build/deploy steps, modifying the aspect system), **always update both `README.md` and `AGENTS.md`** in the same commit
or PR. This ensures the documentation stays accurate for both human readers and AI agents working on this repository.

If a user's request contradicts existing documented conventions, update the documentation to reflect the new direction
in the same change — documentation should always match the actual conventions in use, not prior ones.

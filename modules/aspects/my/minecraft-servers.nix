{
  config,
  lib,
  den,
  inputs,
  ...
}:
{
  flake-file.inputs.nix-minecraft = {
    url = "github:Infinidoge/nix-minecraft";

    inputs = {
      flake-compat.follows = "flake-compat";
      nixpkgs.follows = "nixpkgs";
      systems.follows = "systems";
    };
  };

  # `worlds` is an attrset keyed by world name:
  #   <name> = {
  #     port = <int>;        # game port - drives both serverProperties.server-port and DNS below
  #     server = pkgs: {...}; # the rest of services.minecraft-servers.servers.<name> (package,
  #                           # remaining serverProperties, symlinks, etc.) - a function since
  #                           # `pkgs` isn't available yet at the aspect's own call site (see
  #                           # harmony.nix), only once `nixos` is resolved.
  #     mods = {            # optional: Fabric mods by Modrinth slug, resolved into `modsLock` along
  #                         # with their required dependencies (no need to list those)
  #       <slug> = { };     #   newest release build
  #       <slug>.channel = "beta"; # also accept beta (or "alpha") builds
  #       <slug>.side = "client";  # only players install it ("server": only the server; default "both")
  #       <slug>.ifAvailable = true; # never holds `gameVersion` back: left out (and listed under the
  #                                  #   lock's `skipped`) while it has no build for it
  #       <slug>.optional = {   # with `pack`: players choose whether to install it, in the pack's
  #         description = "...";  #   installer, which shows this next to the mod's name
  #         default = false;      #   optional, default true: whether it starts ticked
  #       };
  #     };
  #     gameVersion = "1.21.8"; # optional, with `mods`: pin Minecraft instead of tracking the
  #                             # newest release every mod supports
  #     pack = true;            # optional, with `mods`: serve a self-updating client pack at
  #                             # https://<name>.minecraft.<domain> (see minecraft-servers/build-pack.py)  #   };
  # `port` is kept separate (rather than read out of `server`) so DNS generation below never needs
  # a real `pkgs` at all. `modsLock` is the imported lock file `nix run .#update-minecraft-mods`
  # writes (see the host's own minecraft-servers.nix, which defines that package).
  my.minecraft-servers =
    {
      worlds,
      administrators ? [ ],
      modsLock ? { },
    }:
    { host, ... }:
    let
      inherit (host) domain;
    in
    {
      includes = [
        (den.batteries.unfree [
          "minecraft-server"
          "neoforge"
        ])
      ];

      dataset = {
        # The backup reads a ZFS snapshot (backup.nix), but one taken mid-autosave could still hold
        # a half-written region file - so quiesce every ENABLED world (`create-think-bigger` is
        # currently `enable = false;`, crash-looping, see its own comment - `world.server pkgs` is
        # re-checked here rather than assumed, since nothing else tracks which worlds are actually
        # running) around the snapshot: these run just before and after it's taken.
        #
        # tmux (nix-minecraft's DEFAULT management system - the one it uses for its own stop
        # command - not rcon: `vanilla` doesn't even have rcon enabled, only `chicken-house`
        # does, but every enabled world gets a console tmux socket at
        # `services.minecraft-servers.runDir` (default, unoverridden here: `/run/minecraft`)
        # regardless). `send-keys` just injects keystrokes with no synchronous ack, so `sleep 5`
        # after `save-all` approximates "done" for worlds this size - the same fixed-wait
        # mcrcon's own `-w` flag exists for. `|| true` on every call: a world that happens to be
        # stopped when the daily timer fires isn't being written to anyway, so failing to
        # quiesce it is harmless and must not abort backing up the OTHER worlds sharing this
        # dataset.
        backup =
          { pkgs, ... }:
          let
            enabledWorldNames = builtins.attrNames (lib.filterAttrs (_: world: (world.server pkgs).enable or true) worlds);
            sendCommand =
              command:
              lib.concatMapStrings (world: ''
                ${tmux} -S ${lib.escapeShellArg "/run/minecraft/${world}.sock"} send-keys ${lib.escapeShellArg command} Enter || true
              '') enabledWorldNames;
            tmux = "${pkgs.tmux}/bin/tmux";
          in
          {
            backupCleanupCommand = sendCommand "save-on";
            backupPrepareCommand = sendCommand "save-off" + sendCommand "save-all" + "sleep 5\n";
          };

        guestAccess = true;
        name = "minecraft-worlds";
        pool = "metalminds";
        samba = true;
        # One nix-minecraft-generated `minecraft-server-<world>.service` per world - all share this
        # one dataset (`dataDir` below), so all need to wait on it.
        units = map (world: "minecraft-server-${world}") (lib.attrNames worlds);
      };

      nixos =
        { config, pkgs, ... }:
        let
          # A world with `mods` gets its Fabric server AND its mods from `modsLock` (written by
          # `nix run .#update-minecraft-mods`, see minecraft-servers/update-mods.py), never from
          # `fabricServers.fabric` (latest) - #896's nix-minecraft bump once moved `vanilla` onto
          # Minecraft 26.3 while every mod was still a 26.2 build, and Fabric Loader refused to start
          # (a silent crash loop: nix-minecraft's tmux wrapper swallows the JVM's output). With the
          # game version pinned in the same lock as the mods, only the updater moves it, and only
          # to a version every mod already supports.
          lockedServer =
            name: world: server:
            let
              escapedVersion = lib.replaceStrings [ "." " " ] [ "_" "_" ] locked.gameVersion;
              locked =
                modsLock.${name}
                  or (throw "my.minecraft-servers: world `${name}` has `mods` but no lock entry - run `nix run .#update-minecraft-mods`");
            in
            assert lib.assertMsg
              (
                # Compares each mod's channel and side too (not just the set of names), so switching
                # a mod to e.g. `channel = "beta"` also demands a re-resolve. Only the listed mods:
                # the dependencies the updater pulled in (`requiredBy`) are its business. An
                # `ifAvailable` mod with no build for the locked version is under `skipped` instead.
                lib.mapAttrs (_: mod: {
                  channel = mod.channel or "release";
                  ifAvailable = mod.ifAvailable or false;
                  side = mod.side or "both";
                }) world.mods == (
                  lib.mapAttrs (_: mod: {
                    inherit (mod) channel side;
                    ifAvailable = mod.ifAvailable or false;
                  }) (lib.filterAttrs (_: mod: !(mod ? requiredBy)) locked.mods)
                  // lib.mapAttrs (_: mod: {
                    inherit (mod) channel side;
                    ifAvailable = true;
                  }) (locked.skipped or { })
                )
                && (world.gameVersion or locked.gameVersion) == locked.gameVersion
              )
              "my.minecraft-servers: `${name}`'s lock is out of date with its `mods` (names, channels, sides or `ifAvailable`)/`gameVersion` - run `nix run .#update-minecraft-mods`";
            {
              # nix-minecraft's `mkTextileServer` doesn't inherit the JDK from the vanilla server
              # it wraps (`vanillaServers.<version>.java` - nix-minecraft's own pick, the newest
              # JDK it packages for anything past Java 8) - it uses nixpkgs' ambient
              # `jre_headless`, and a server newer than that JDK exits instantly with
              # UnsupportedClassVersionError (happened 2026-08-24: 26.2 needed Java 25, ambient
              # was 21). Always run what nix-minecraft runs its own vanilla server on instead.
              package = pkgs.fabricServers."fabric-${escapedVersion}".override {
                jre_headless = pkgs.vanillaServers."vanilla-${escapedVersion}".java;
              };

              symlinks = (server.symlinks or { }) // {
                mods = pkgs.linkFarmFromDrvs "mods" (
                  lib.mapAttrsToList (_: mod: pkgs.fetchurl { inherit (mod) sha512 url; }) (
                    lib.filterAttrs (_: mod: mod.side != "client") locked.mods
                  )
                );
              };
            };
          # Built from the same lock as the server, and with the Fabric Loader the server actually
          # runs, so a player's game and the world can't disagree on a version.
          pack =
            name: world:
            pkgs.runCommand "minecraft-pack-${name}"
              {
                nativeBuildInputs = [ pkgs.python3 ];
                passAsFile = [ "spec" ];

                spec = builtins.toJSON {
                  inherit (modsLock.${name}) gameVersion;
                  address = "${name}.minecraft.${domain}";

                  # What players see - the Prism instance, the server list - and so also the zip's
                  # file name (see build-pack.py): `chicken-house` on silverlight.nexus is "Chicken
                  # House – Silverlight Nexus". An en dash rather than e.g. `|`, which Windows forbids
                  # in file names.
                  label =
                    let
                      titleCase =
                        separator: string:
                        lib.concatMapStringsSep " " (word: lib.toUpper (lib.substring 0 1 word) + lib.substring 1 (-1) word) (
                          lib.splitString separator string
                        );
                    in
                    "${titleCase "-" name} – ${titleCase "." domain}";

                  loaderVersion = config.services.minecraft-servers.servers.${name}.package.passthru.loader.loaderVersion;

                  # `optional` isn't locked - it only changes the pack, not what gets resolved - and
                  # only a listed mod can be optional, never a dependency something else needs.
                  mods = lib.mapAttrs (slug: mod: {
                    inherit (mod)
                      sha512
                      side
                      title
                      url
                      ;

                    optional =
                      let
                        # Dependencies aren't listed, so they're never optional.
                        listed = world.mods.${slug} or { };
                      in
                      if listed ? optional then
                        {
                          inherit (listed.optional) description;
                          default = listed.optional.default or true;
                        }
                      else
                        null;
                  }) modsLock.${name}.mods;
                };
              }
              ''
                mkdir $out
                python3 ${./minecraft-servers/build-pack.py} "$specPath" ${
                  pkgs.fetchurl {
                    hash = "sha256-qPuyTcYEJ46X9GiOgtPZGjGLmO/AjV2/y8vKtkQ9EWw=";
                    url = "https://github.com/packwiz/packwiz-installer-bootstrap/releases/download/v0.0.3/packwiz-installer-bootstrap.jar";
                  }
                } $out
              '';
        in
        {
          imports = [ (inputs.nix-minecraft.nixosModules.minecraft-servers or { }) ];
          nixpkgs.overlays = [ (inputs.nix-minecraft.overlay or { }) ];

          services = {
            minecraft-servers = {
              enable = true;
              dataDir = "/metalminds/minecraft-worlds";
              environmentFile = config.age.secrets."minecraft-servers.env".path;
              eula = true;
              openFirewall = true;

              servers = lib.mapAttrs (
                name: world:
                let
                  server = world.server pkgs;
                in
                server
                // lib.optionalAttrs (world ? mods) (lockedServer name world server)
                // {
                  serverProperties = (server.serverProperties or { }) // {
                    server-port = world.port;
                  };
                }
              ) worlds;
            };

            # Static files on the world's own hostname - it already has an A record (`terranix`
            # below) pointing here, and nginx.nix supplies the ACME/TLS defaults. Set directly rather
            # than through the `virtual-host` attribute, which would also add a Homepage tile and an
            # Authentik application; the pack has to stay public anyway, since packwiz-installer
            # can't sign in.
            nginx.virtualHosts = lib.mapAttrs' (
              name: world:
              assert lib.assertMsg (world ? mods) "my.minecraft-servers: `${name}` has `pack` but no `mods`";
              lib.nameValuePair "${name}.minecraft.${domain}" {
                enableACME = true;
                forceSSL = true;
                root = pack name world;
              }
            ) (lib.filterAttrs (_: world: world.pack or false) worlds);
          };

          users.users = lib.genAttrs administrators (user: {
            extraGroups = [ "minecraft" ];
          });
        };

      # One inbound rule per world, on its own game port (see modules/aspects/my/meraki.nix).
      port-forward = lib.mapAttrsToList (name: world: {
        inherit (world) port;
        name = "minecraft-${name}";
      }) worlds;

      secrets = { secrets, ... }: {
        "minecraft-servers.env".generator = {
          dependencies = { inherit (secrets) oscar-password; };

          script =
            {
              lib,
              decrypt,
              deps,
              ...
            }:
            ''
              printf 'RCON_PASSWORD="%s"\n' "$(${decrypt} ${lib.escapeShellArg deps.oscar-password.file})"
            '';
        };
      };

      # A world at `<name>.minecraft.${domain}` (an A/CNAME record, same type/content as every
      # other DNS record this host produces - see modules/aspects/my/dns.nix) plus a
      # `_minecraft._tcp` SRV record pointing at that same hostname on its actual game port, so
      # players can connect to `<name>.minecraft.${domain}` without specifying a port. No new
      # attribute needed - unlike the HTTP services in dns.nix, nothing else (nginx, Homepage) needs to
      # know about Minecraft worlds, so this aspect just contributes directly to the shared
      # `terranix` class alongside dns.nix's own contribution (same host, same
      # `host.cloudflare-zone-id` - see modules/den.nix). A plain attrset, not a function - see
      # modules/terranix.nix for why that matters.
      terranix =
        let
          legacyRecords = lib.optionalAttrs (host ? legacy-domain) (recordsFor {
            domain = host.legacy-domain.name;
            prefix = "legacy-";
            zone = host.legacy-domain.cloudflare-zone-id;
          });
          # Same records once per domain/zone pair - see dns.nix's `recordsFor`, which this mirrors
          # ("current-" for `host.domain`, "legacy-" for `host.legacy-domain`, so old world
          # addresses keep resolving too).
          recordsFor =
            {
              domain,
              prefix,
              zone,
            }:
            lib.concatMapAttrs (name: world: {
              "${prefix}minecraft-${name}" = {
                inherit (host.dns-record) content type;
                name = "${name}.minecraft.${domain}";
                proxied = false;
                ttl = 1800;
                zone_id = zone;
              };

              "${prefix}minecraft-${name}-srv" = {
                data = {
                  inherit (world) port;
                  name = "${name}.minecraft.${domain}";
                  priority = 0;
                  proto = "_tcp";
                  target = "${name}.minecraft.${domain}";
                  weight = 0;
                };

                name = "_minecraft._tcp.${name}.minecraft.${domain}";
                priority = 0;
                ttl = 1800;
                type = "SRV";
                zone_id = zone;
              };
            }) worlds;
        in
        lib.optionalAttrs (host ? dns-record) {
          resource.cloudflare_dns_record =
            recordsFor {
              inherit domain;
              prefix = "current-";
              zone = host.cloudflare-zone-id;
            }
            // legacyRecords;
        };
    };

  # Obsolete once nix-minecraft's Fabric server stops using nixpkgs' ambient `jre_headless`: swap
  # that for a stand-in and see whether the stock server's derivation still changes.
  workarounds.minecraft-fabric-java = {
    body = ''
      nix-minecraft's Fabric servers no longer use nixpkgs' ambient `jre_headless`. Check they now
      run their vanilla server's JDK, then drop the `jre_headless` override on `package` in
      modules/aspects/my/minecraft-servers.nix.
    '';

    obsolete =
      let
        inherit (config.flake.nixosConfigurations.harmony) pkgs;
        swapped = pkgs.extend (_: prev: { jre_headless = prev.hello; });
      in
      pkgs.fabric-server.drvPath == swapped.fabric-server.drvPath;
  };
}

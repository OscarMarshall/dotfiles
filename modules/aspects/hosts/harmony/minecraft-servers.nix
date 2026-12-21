{
  lib,
  inputs,
  my,
  ...
}:
let
  # Written by `nix run .#update-minecraft-mods` (below) - never edit by hand. Every world with
  # `mods` takes both its Minecraft version and its mod jars from here (see
  # modules/aspects/my/minecraft-servers.nix).
  lockFile = ./minecraft-mods.lock.json;
  whitelist = {
    AshamedMunchkin = "330378c0-3b95-44ad-a16f-63c51c87997a";
    birdonapalmtree = "81c5ebad-8cd8-46b1-8267-93fe7ace11dc";
    rawriana2200 = "9b34899e-073a-49e5-8123-f60a8ae4965d";
    sunsetfunset = "ba9c558c-3546-4cdb-876d-e4a7853b76c9";
    tishara_T = "3831d61e-3a13-499c-badb-ec2babf30374";
  };
  worlds = {
    chicken-house = {
      # Pinned: a Minecraft upgrade rewrites the world irreversibly, and this one has no reason
      # to chase new releases - the updater still keeps its mods current within 1.21.8.
      gameVersion = "1.21.8";

      mods = {
        autowhitelist = { };
        ferrite-core = { };
        jade = { };
        lithium = { };
        rei = { };
      };

      port = 25566;

      server = pkgs: {
        inherit whitelist;
        enable = true;

        serverProperties = {
          enable-rcon = true;
          "rcon.password" = "@RCON_PASSWORD@";
          "rcon.port" = 25576;
          white-list = true;
        };
      };
    };

    create-think-bigger = {
      port = 25567;

      server = pkgs: {
        inherit whitelist;
        # Crash-loops on boot: moonlight-1.21-2.18.13-neoforge.jar's moonlight-common.mixins.json
        # has no "refmap" field, so Mixin can't resolve the embedded moonlight-common-refmap.json
        # and PoiMixin's (required) injection fails, aborting the JVM before the world loads. Needs
        # a mod-jar fix in mods/ (unmanaged by Nix) - disabled until then.
        enable = false;
        package = pkgs.neoforgeServers.neoforge-1_21_1;

        serverProperties = {
          enable-rcon = true;
          "rcon.password" = "@RCON_PASSWORD@";
          "rcon.port" = 25577;
          white-list = true;
        };
      };
    };

    # Unpinned: follows the newest Minecraft release that every mod below has a build for.
    vanilla = {

      # Every mod goes wherever Modrinth says it's supported: `side = "client"` only for the ones it
      # marks unsupported on servers. Players can opt out of anything that isn't an optimization or a
      # bug fix (`optional` - only the pack asks; the server always runs its share).
      mods = {
        appleskin.optional.description = "Shows how much hunger and saturation food restores, on the hotbar.";
        badoptimizations.side = "client";
        # Admin tools: pre-generating terrain (for Distant Horizons' far-off views, too) and profiling.
        chunky.side = "server";

        controlify = {
          optional.description = "Play with a game controller: full gamepad support, with button prompts and radial menus.";
          side = "client";
        };

        debugify = { };
        distanthorizons.optional.description = "Renders far-off terrain in simplified detail, for a much longer view distance. Demanding on CPU and disk.";
        dynamic-fps.side = "client";
        entityculling.side = "client";
        ferrite-core = { };
        immediatelyfast.side = "client";

        inventory-profiles-next = {
          optional.description = "Inventory sorting, auto-refilling hotbar stacks, and saved gear profiles.";
          side = "client";
        };

        iris = {
          optional.description = "Shader pack support. Does nothing until you pick a shader pack in Video Settings.";
          side = "client";
        };

        jade.optional.description = "Shows what you're looking at - block, mob, or machine contents - in a tooltip.";

        jei = {
          # JEI only publishes betas for new Minecraft versions for weeks after release.
          channel = "beta";
          optional.description = "Browse every item and look up its crafting recipes and uses.";
        };

        krypton = { };

        lambdynamiclights = {
          optional.description = "Torches and other light sources light up the area around you while held.";
          side = "client";
        };

        litematica = {
          optional.description = "Shows a schematic as a see-through hologram in the world, to build from block by block.";
          side = "client";
        };

        lithium = { };

        modmenu = {
          ifAvailable = true;
          optional.description = "Lists your mods and opens their settings from the title and pause screens.";
          side = "client";
        };

        moreculling = {
          ifAvailable = true;
          side = "client";
        };

        mouse-tweaks = {
          optional.description = "Faster inventory handling: drag to split or move stacks, scroll to move items.";
          side = "client";
        };

        packet-fixer = { };

        reeses-sodium-options = {
          optional.description = "A cleaner, searchable layout for the Video Settings screen.";
          side = "client";
        };

        sodium.side = "client";

        sodium-extra = {
          optional.description = "Extra video settings: per-particle and animation toggles, fog, an FPS counter, and more.";
          side = "client";
        };

        spark.side = "server";
        xaeros-minimap.optional.description = "A minimap in the corner of your screen, with waypoints.";
        xaeros-world-map.optional.description = "A full-screen map of everywhere you've explored.";

        zoomify = {
          optional.description = "A key to zoom in, like a spyglass.";
          side = "client";
        };
      };

      pack = true;
      port = 25565;

      server = pkgs: {
        inherit whitelist;
        enable = true;
        enableReload = true;
        serverProperties.white-list = true;
      };
    };
  };
in
{
  den.aspects.harmony.provides.minecraft-servers.includes = [
    (my.minecraft-servers {
      inherit worlds;
      administrators = [ "oscar" ];
      modsLock = lib.importJSON lockFile;
    })
  ];

  # `nix run .#update-minecraft-mods` - re-resolves every world's `mods` against Modrinth and
  # rewrites `lockFile` in place (run from anywhere inside this repo's checkout). Also run daily by
  # .github/workflows/update-minecraft-mods.yml, which opens a PR with the result.
  perSystem =
    { pkgs, ... }:
    let
      spec = pkgs.writeText "minecraft-mods-spec.json" (
        builtins.toJSON {
          # Every game version nix-minecraft can build a Fabric server for - the updater never
          # picks one outside this set, so a lock it writes always evaluates.
          availableGameVersions = lib.attrNames (lib.importJSON "${inputs.nix-minecraft}/pkgs/fabric-servers/game_locks.json");

          worlds = lib.mapAttrs (_: world: {
            gameVersion = world.gameVersion or null;
            loader = "fabric";

            mods = lib.mapAttrs (_: mod: {
              channel = mod.channel or "release";
              ifAvailable = mod.ifAvailable or false;
              side = mod.side or "both";
            }) world.mods;
          }) (lib.filterAttrs (_: world: world ? mods) worlds);
        }
      );
    in
    {
      # The updater's version choice, against a fake Modrinth (no network in the sandbox).
      checks.update-minecraft-mods = pkgs.runCommand "update-minecraft-mods-test" { nativeBuildInputs = [ pkgs.python3 ]; } ''
        python3 -I ${../../my/minecraft-servers/test_update_mods.py} ${../../my/minecraft-servers/update-mods.py}
        touch $out
      '';

      packages.update-minecraft-mods = pkgs.writeShellApplication {
        name = "update-minecraft-mods";

        runtimeInputs = [
          pkgs.git
          pkgs.python3
        ];

        text = ''
          cd "$(git rev-parse --show-toplevel)"
          python3 ${../../my/minecraft-servers/update-mods.py} ${spec} modules/aspects/hosts/harmony/minecraft-mods.lock.json
        '';
      };
    };
}

{ inputs, ... }: {
  # context7 and mcp-nixos are genuinely shared: plain doc lookup with no secrets, and useful to
  # every MCP-integrated program (Claude Code, OpenCode, ...). Servers that are Claude-specific (or
  # need a secret) live in `my.claude` instead, under `programs.claude-code.mcpServers`.
  my.mcp-servers.homeManager = { pkgs, ... }: {
    programs.mcp = {
      enable = true;

      servers = {
        context7.command = "${pkgs.context7-mcp}/bin/context7-mcp";

        # fastmcp 3.4.7 fails one of its own tests in nixpkgs (an OAuth proxy storage test finds an
        # extra `issuer` field), so nixpkgs' mcp-nixos doesn't build. Skip that test until nixpkgs'
        # own mcp-nixos builds again.
        nixos.command = "${
          pkgs.mcp-nixos.override {
            python3Packages = pkgs.python3Packages.overrideScope (
              _: prev: {
                fastmcp = prev.fastmcp.overridePythonAttrs (old: {
                  disabledTests = old.disabledTests or [ ] ++ [ "test_storage_data_structure" ];
                });
              }
            );
          }
        }/bin/mcp-nixos";
      };
    };
  };

  workarounds.mcp-nixos-fastmcp = {
    body = ''
      nixpkgs' own mcp-nixos builds again (Hydra has it), so fastmcp passes its tests. Use plain
      `pkgs.mcp-nixos` in modules/aspects/my/mcp-servers.nix, and drop this entry.
    '';

    obsoleteIfCached = inputs.nixpkgs.legacyPackages.x86_64-linux.mcp-nixos;
  };
}

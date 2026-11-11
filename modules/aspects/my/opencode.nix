{ inputs, my, ... }: {
  my.opencode = { user, ... }: {
    includes = [
      my.mcp-servers
      my.proton-pass
    ];

    homeManager = { config, pkgs, ... }: {
      programs.opencode = {
        enable = true;
        # Picks up `my.mcp-servers`' shared servers (context7) from `programs.mcp`.
        enableMcpIntegration = true;

        settings = {
          # Nix owns the package; a self-update would write into ~/.opencode and shadow it.
          autoupdate = false;

          mcp = {
            # Wrapped for the same reason as my.claude's github MCP server: a `proton-pass.secrets`
            # path is an unexpanded `${XDG_RUNTIME_DIR}/...`, which OpenCode's `{file:...}`
            # env interpolation would take literally.
            github = {
              command = [
                "${pkgs.writeShellScript "opencode-github-mcp-server-wrapper" ''
                  export GITHUB_PERSONAL_ACCESS_TOKEN="$(cat ${config.proton-pass.secrets.github-mcp-server-github-access-token.path})"
                  exec ${pkgs.github-mcp-server}/bin/github-mcp-server stdio
                ''}"
              ];

              type = "local";
            };

            nixos = {
              command = [ "${pkgs.mcp-nixos}/bin/mcp-nixos" ];
              type = "local";
            };
          };

          plugin = [ inputs.ponytail ];
        };
      };

      # Same Proton Pass item my.claude reads for its GitHub MCP server - declared again here so
      # OpenCode doesn't silently depend on my.claude also being included. Identical `uri`
      # definitions merge cleanly.
      proton-pass.secrets.github-mcp-server-github-access-token.uri = "pass://Personal/GitHub MCP Server/API Key";
    };

    # `preserve` (modules/aspects/my/preserve.nix) is inert without my.preservation.
    preserve.users.${user.userName}.directories = [
      ".local/share/opencode" # provider auth (auth.json), sessions, snapshots
      ".local/state/opencode" # prompt history, recent models
    ];
  };
}

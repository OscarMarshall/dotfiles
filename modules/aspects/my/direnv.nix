{
  my.direnv = { user, ... }: {
    homeManager.programs.direnv = {
      enable = true;
      nix-direnv.enable = true;
    };

    # The allow-list. `preserve` (modules/aspects/my/preserve.nix) is inert without my.preservation.
    preserve.users.${user.userName}.directories = [ ".local/share/direnv" ];
  };
}

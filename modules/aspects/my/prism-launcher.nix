{
  my.prism-launcher = { user, ... }: {
    homeManager = { pkgs, ... }: { home.packages = [ pkgs.prismlauncher ]; };
    # Instances, worlds, mods and the Microsoft account login all live here - lost on every boot on
    # an ephemeral-root host without this. `preserve` (modules/aspects/my/preserve.nix) is inert
    # wherever my.preservation isn't included.
    preserve.users.${user.userName}.directories = [ ".local/share/PrismLauncher" ];
  };
}

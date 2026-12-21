{ den, ... }: {
  my.chrome = {
    includes = [ (den.batteries.unfree [ "google-chrome" ]) ];
    homeManager = { pkgs, ... }: { home.packages = [ pkgs.google-chrome ]; };
  };
}

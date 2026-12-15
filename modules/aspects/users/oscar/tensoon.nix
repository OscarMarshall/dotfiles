# oscar's config on tensoon only (den routes `provides.<host>` to that host).
{ my, ... }: {
  den.aspects.oscar.provides.tensoon.includes = [
    # Pictures into harmony's Immich - which is why tensoon's `persist` backup (tensoon.nix) can
    # skip ~/Pictures - except the screenshots Noctalia saves to Pictures/Screenshots, which stay
    # local only.
    (my.immich-upload {
      apiKey = "pass://Personal/Immich API Key - Auto Upload/API Key";
      folder = "Pictures";
      ignore = "Screenshots/**";
      url = "https://immich.silverlight.nexus";
    })
    # ~/Documents, two-way with harmony's Nextcloud (backed up from harmony) - so tensoon's
    # `persist` backup can skip it. The folder pairing is a one-time step in the client (see
    # my/nextcloud-client.nix): local ~/Documents <-> remote /Documents.
    my.nextcloud-client
  ];
}

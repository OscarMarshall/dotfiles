# LibreOffice as the local office suite, for documents in the Nextcloud-synced ~/Documents
# (my.nextcloud-client). It is the engine harmony's Collabora Online (my.collabora-online) is built
# on, so a file edited offline here renders the same when reopened in the browser, and vice versa.
# Collabora stays the choice for shared / co-edited documents; this covers offline editing.
#
# PDFs are left to my.papers.
{ lib, ... }:
let
  byApp = {
    "calc.desktop" = [
      "application/vnd.oasis.opendocument.spreadsheet"
      "application/vnd.oasis.opendocument.spreadsheet-template"
      "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
      "application/vnd.openxmlformats-officedocument.spreadsheetml.template"
      "application/vnd.ms-excel"
      "text/csv"
    ];

    "impress.desktop" = [
      "application/vnd.oasis.opendocument.presentation"
      "application/vnd.oasis.opendocument.presentation-template"
      "application/vnd.openxmlformats-officedocument.presentationml.presentation"
      "application/vnd.openxmlformats-officedocument.presentationml.template"
      "application/vnd.ms-powerpoint"
    ];

    "writer.desktop" = [
      "application/vnd.oasis.opendocument.text"
      "application/vnd.oasis.opendocument.text-template"
      "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
      "application/vnd.openxmlformats-officedocument.wordprocessingml.template"
      "application/msword"
      "application/rtf"
    ];
  };
in
{
  my.office = { user, ... }: {
    homeManager = { pkgs, ... }: {
      home.packages = [ pkgs.libreoffice-fresh ];

      # No desktop environment picks defaults on tensoon (see my.papers), so set them explicitly.
      xdg.mimeApps = {
        enable = true;
        defaultApplications = lib.concatMapAttrs (app: types: lib.genAttrs types (_: app)) byApp;
      };
    };

    # User profile: settings, recent documents, autocorrect, custom dictionaries. `preserve`
    # (modules/aspects/my/preserve.nix) is inert without my.preservation.
    preserve.users.${user.userName}.directories = [ ".config/libreoffice" ];
  };
}

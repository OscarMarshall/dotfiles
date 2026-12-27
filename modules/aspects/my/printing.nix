# Printing: CUPS plus avahi's mDNS resolver, so network printers advertised over Bonjour/IPP
# Everywhere are discovered and resolvable without a manual queue.
{
  my.printing = {
    nixos = {
      # The Brother MFC-8460N (advertised over mDNS as "Brother DCP-8065DN") can't be used
      # driverless: its IPP server rejects every Get-Printer-Attributes request with
      # server-error-version-not-supported, so CUPS can't create a temporary queue for it and the
      # GTK print dialog hangs on "Getting printer information...". Instead, a permanent queue sends
      # raw PCL to its JetDirect port (9100), using CUPS's built-in generic PCL driver. It's addressed by
      # its mDNS hostname (resolved through nssmdns4, below), not an IP, so a new DHCP lease can't break it.
      hardware.printers.ensurePrinters = [
        {
          description = "Brother MFC-8460N";
          deviceUri = "socket://MFC-8460.local:9100";
          model = "drv:///sample.drv/generpcl.ppd";
          name = "Brother_MFC-8460N";
        }
      ];

      services = {
        avahi = {
          enable = true;
          nssmdns4 = true;
        };

        printing.enable = true;
      };
    };

    # Configured printers. `preserve` (modules/aspects/my/preserve.nix) is inert without
    # my.preservation.
    preserve.directories = [ "/var/lib/cups" ];
  };
}

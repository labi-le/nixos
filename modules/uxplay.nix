{ pkgs, ... }:

{
  #networking.firewall.allowedTCPPorts = [ 7000 7001 7100 ];
  #networking.firewall.allowedUDPPorts = [ 5353 6000 6001 7011 ];

  services.avahi = {
    enable = true;
    nssmdns4 = true;
    openFirewall = true;
    settings.publish = {
      disable-publishing = false;
      disable-user-service-publishing = false;
      publish-addresses = true;
      publish-workstation = true;
      publish-domain = true;
    };
  };

  users.groups.netdev = { };

  systemd.services.avahi-daemon.serviceConfig.ExecStartPre = [
    "+${pkgs.coreutils}/bin/rm -f /run/avahi-daemon/pid"
  ];

  environment.systemPackages = with pkgs; [
    uxplay
  ];

}

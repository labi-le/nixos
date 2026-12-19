{
  config,
  user,
  pkgs,
  lib,
  ...
}:
let
  net = config.network;
  externalIpFile = config.services.external-ip.addressFile;
  awgNatApply = pkgs.writeShellScript "awg-nat-apply" ''
    set -euo pipefail

    WAN_IP=""
    if [ -r ${externalIpFile} ]; then
      WAN_IP=$(${pkgs.gnugrep}/bin/grep -m1 -E '^[0-9]+(\.[0-9]+){3}$' ${externalIpFile} || true)
    fi

    {
      printf 'table ip awg\n'
      printf 'delete table ip awg\n'
      printf 'table ip awg {\n'
      if [ -n "$WAN_IP" ]; then
        printf '  chain prerouting {\n'
        printf '    type nat hook prerouting priority dstnat + 10; policy accept;\n'
        printf '    iifname "${net.vpnInterface}" ip daddr %s dnat to ${net.serverAddress}\n' "$WAN_IP"
        printf '  }\n'
      fi
      printf '  chain postrouting {\n'
      printf '    type nat hook postrouting priority srcnat + 10; policy accept;\n'
      printf '    ip saddr ${net.vpnSubnet} oifname "${net.lanInterface}" masquerade\n'
      printf '  }\n'
      printf '}\n'
    } | nft -f -

    if [ -z "$WAN_IP" ]; then
      echo "external IP is unavailable; hairpin DNAT skipped, masquerade installed" >&2
      exit 1
    fi
  '';
  awgNatTeardown = pkgs.writeShellScript "awg-nat-teardown" ''
    set -euo pipefail
    [ "''${SERVICE_RESULT:-}" = success ] || exit 0
    exec nft delete table ip awg
  '';
in
{
  assertions = [
    {
      assertion = net.lanInterface != null;
      message = "network.lanInterface must be set on hosts importing modules/awg.";
    }
  ];

  age.secrets.awg-env = {
    file = ./../../secrets/awg/env.age;
    owner = user.name;
    group = "docker";
    mode = "0400";
  };

  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 51821 ];
    allowedUDPPorts = [ 51820 ];

    extraCommands = ''
      iptables -A INPUT  -i ${net.vpnInterface} -d ${net.vpnAddress} -p udp --dport 53 -j ACCEPT
      iptables -A INPUT  -i ${net.vpnInterface} -d ${net.vpnAddress} -p tcp --dport 53 -j ACCEPT
      iptables -A INPUT  -i ${net.vpnInterface} -d 10.0.0.0/8     -j DROP
      iptables -A INPUT  -i ${net.vpnInterface} -d 172.16.0.0/12  -j DROP
      iptables -A INPUT  -i ${net.vpnInterface} -d 192.168.0.0/16 -j DROP

      iptables -A FORWARD -i ${net.vpnInterface} -d 198.18.1.0/24 -j ACCEPT
      iptables -A FORWARD -i ${net.vpnInterface} -d 10.0.0.0/8     -j DROP
      iptables -A FORWARD -i ${net.vpnInterface} -d 172.16.0.0/12  -j DROP
      iptables -A FORWARD -i ${net.vpnInterface} -d 192.168.0.0/16 -j DROP
    '';
  };

  systemd.services.awg-nat = {
    description = "Install host-side NAT for the amnezia-wg-easy tunnel in a dedicated table ip awg";
    after = [
      "network-online.target"
      "dnsmasq.service"
      "external-ip.service"
    ];
    wants = [
      "network-online.target"
      "external-ip.service"
    ];
    path = [ pkgs.nftables ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      Restart = "on-failure";
      RestartSec = 30;
      ExecStart = "${awgNatApply}";
      ExecReload = "${awgNatApply}";
      ExecStopPost = "-${awgNatTeardown}";
    };
    wantedBy = [ "multi-user.target" ];
  };

  services.external-ip.reloadUnits = [ "awg-nat.service" ];

  systemd.services."docker-amnezia-wg-easy" = {
    after = [ "awg-nat.service" ];
    wants = [ "awg-nat.service" ];
  };

  imports = [
    ../external-ip.nix
    ./compose.nix
  ];

  services.dnsmasq.settings = {
    interface = lib.mkForce [
      "lo"
      net.vpnInterface
    ];
    bind-interfaces = lib.mkForce false;
    bind-dynamic = true;
    cache-size = lib.mkForce 0;
  };
}

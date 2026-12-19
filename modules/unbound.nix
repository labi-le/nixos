{
  config,
  lib,
  pkgs,
  ...
}:

let
  lanInterface = config.network.lanInterface;
  lanAddress = config.network.serverAddress;
  lanNetwork = config.network.lanSubnet;
  vpnInterface = config.network.vpnInterface;
  vpnAddress = config.network.vpnAddress;
  vpnNetwork = config.network.vpnSubnet;
  localPort = 5335;
  tlsHost = "labile.cc";
  tlsCertDir = "/var/lib/acme/${tlsHost}";
  tlsGroup = "dns-tls";
  tlsPort = 853;
  dohHost = "dns.labile.cc";
  dohPort = 8443;
  stateDir = config.services.unbound.stateDir;
  rpzDir = "${stateDir}/rpz";
  blockZone = "${rpzDir}/ads.zone";
  blockUrl = "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/rpz/pro.plus.txt";
  blockMinRules = 300000;
  adsTag = "ads";
  rpzMetrics = "/var/lib/prometheus-node-textfile-collector/unbound-rpz.prom";

  localAllow = [
    "conn-service-eu-04.allawnos.com"
    "conn-service-eu-05.allawnos.com"
  ];
  localBlock = [
    "adfox.ru"
    "vk-portal.net"
    "smi2.ru"
    "adspynet.com"
    "carrotquest.io"
  ];

  zoneHead = ''
    $TTL 3600
    @ IN SOA localhost. root.localhost. 1 3600 1200 604800 3600
    @ IN NS localhost.
  '';

  triggers =
    action: names:
    lib.concatMapStrings (n: "${n} IN CNAME ${action}\n*.${n} IN CNAME ${action}\n") names;

  seedZoneFile = pkgs.writeText "unbound-rpz-seed.zone" zoneHead;

  localZoneFile = pkgs.writeText "unbound-rpz-local.zone" (
    zoneHead + triggers "rpz-passthru." localAllow + triggers "." localBlock
  );
in
{
  assertions = [
    {
      assertion = lanInterface != null;
      message = "network.lanInterface must be set on hosts importing modules/unbound.nix.";
    }
  ];

  services.unbound = {
    enable = true;
    package = pkgs.unbound-with-systemd.override { withDoH = true; };
    resolveLocalQueries = false;
    enableRootTrustAnchor = true;
    localControlSocketPath = "/run/unbound/unbound.ctl";

    settings = {
      server = {
        define-tag = ''"${adsTag}"'';
        module-config = ''"respip validator iterator"'';

        interface = [
          "127.0.0.1@${toString localPort}"
          "${lanAddress}@${toString tlsPort}"
          "${vpnAddress}@${toString tlsPort}"
          "${lanAddress}@${toString dohPort}"
          "${vpnAddress}@${toString dohPort}"
        ];

        tls-port = tlsPort;
        https-port = dohPort;
        http-endpoint = ''"/dns-query"'';
        tls-service-key = ''"${tlsCertDir}/key.pem"'';
        tls-service-pem = ''"${tlsCertDir}/fullchain.pem"'';

        access-control = [
          "127.0.0.0/8 allow"
          "${lanNetwork} allow"
          "${vpnNetwork} allow"
          "0.0.0.0/0 allow"
        ];

        deny-any = true;
        ip-ratelimit = 1000;
        incoming-num-tcp = 300;
        tcp-idle-timeout = 8000;

        access-control-tag = [
          ''${lanNetwork} "${adsTag}"''
          ''${vpnNetwork} "${adsTag}"''
          ''0.0.0.0/0 "${adsTag}"''
        ];

        ip-freebind = true;
        do-ip6 = false;

        num-threads = 2;
        so-reuseport = true;
        msg-cache-size = "64m";
        rrset-cache-size = "128m";
        msg-cache-slabs = 4;
        rrset-cache-slabs = 4;
        key-cache-slabs = 4;
        infra-cache-slabs = 4;

        qname-minimisation = true;
        harden-glue = true;
        harden-dnssec-stripped = true;
        harden-below-nxdomain = true;
        harden-referral-path = true;
        harden-algo-downgrade = true;
        aggressive-nsec = true;

        prefetch = true;
        prefetch-key = true;
        serve-expired = true;
        serve-expired-ttl = 86400;
        serve-expired-ttl-reset = true;

        edns-buffer-size = 1232;
        unwanted-reply-threshold = 10000000;
        ratelimit = 1000;
        hide-identity = true;
        hide-version = true;
        do-not-query-localhost = true;
        extended-statistics = true;
        log-replies = true;
      };

      auth-zone = [
        {
          name = ''"."'';
          primary = [
            "192.0.32.132"
            "192.0.47.132"
            "170.247.170.2"
            "192.33.4.12"
            "199.7.91.13"
            "192.5.5.241"
            "193.0.14.129"
          ];
          zonefile = ''"${stateDir}/root.zone"'';
          for-downstream = false;
          for-upstream = true;
          fallback-enabled = true;
        }
      ];

      rpz = [
        {
          name = ''"rpz.local."'';
          zonefile = ''"${localZoneFile}"'';
          tags = ''"${adsTag}"'';
        }
        {
          name = ''"rpz.ads."'';
          zonefile = ''"${blockZone}"'';
          tags = ''"${adsTag}"'';
          rpz-action-override = "nodata";
          rpz-log = true;
          rpz-log-name = ''"${adsTag}"'';
        }
      ];
    };
  };

  networking.firewall.interfaces = {
    "${lanInterface}" = {
      allowedTCPPorts = [
        tlsPort
        dohPort
      ];
    };
    "${vpnInterface}" = {
      allowedUDPPorts = [ 53 ];
      allowedTCPPorts = [
        53
        tlsPort
        dohPort
      ];
    };
  };

  systemd.services.unbound = {
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    preStart = ''
      mkdir -p ${rpzDir}
      chmod 0750 ${rpzDir}
      if [ ! -s ${blockZone} ]; then
        install -m 0640 ${seedZoneFile} ${blockZone}
      fi
    '';
    serviceConfig = {
      SupplementaryGroups = [ tlsGroup ];
      LogRateLimitIntervalSec = "30s";
      LogRateLimitBurst = 3000;
    };
  };

  systemd.services.unbound-rpz-update = {
    description = "Refresh the unbound RPZ blocklist";
    wants = [ "network-online.target" ];
    after = [
      "network-online.target"
      "unbound.service"
    ];
    path = with pkgs; [
      curl
      coreutils
      gnugrep
      config.services.unbound.package
    ];
    serviceConfig = {
      Type = "oneshot";
      User = config.services.unbound.user;
      Group = config.services.unbound.group;
    };
    script = ''
      set -euo pipefail

      new="${rpzDir}/.ads.zone.new"
      status=0
      rules=0
      last_success=0
      if [ -r "${rpzMetrics}" ]; then
        last_success="$(${pkgs.gnugrep}/bin/grep -m1 '^unbound_rpz_update_last_success_timestamp_seconds ' "${rpzMetrics}" 2>/dev/null | ${pkgs.coreutils}/bin/cut -d' ' -f2 || true)"
      fi
      last_success="''${last_success:-0}"

      if [ "$last_success" = 0 ] && [ -r ${blockZone} ]; then
        last_success="$(${pkgs.coreutils}/bin/stat -c %Y ${blockZone} 2>/dev/null || echo 0)"
      fi

      finish() {
        rc=$?
        trap - EXIT
        rm -f "$new"
        if [ "$rc" -ne 0 ]; then
          status=0
        fi
        tmp="${rpzDir}/.unbound-rpz.prom.$$"
        now="$(${pkgs.coreutils}/bin/date +%s)"
        printf '# HELP unbound_rpz_update_success 1 when the latest RPZ refresh activated a valid zone.\n# TYPE unbound_rpz_update_success gauge\nunbound_rpz_update_success %s\n# HELP unbound_rpz_update_last_success_timestamp_seconds Unix time of the last activated RPZ refresh.\n# TYPE unbound_rpz_update_last_success_timestamp_seconds gauge\nunbound_rpz_update_last_success_timestamp_seconds %s\n# HELP unbound_rpz_update_last_attempt_timestamp_seconds Unix time of the latest RPZ refresh attempt.\n# TYPE unbound_rpz_update_last_attempt_timestamp_seconds gauge\nunbound_rpz_update_last_attempt_timestamp_seconds %s\n# HELP unbound_rpz_update_rules Number of CNAME rules in the latest activated zone.\n# TYPE unbound_rpz_update_rules gauge\nunbound_rpz_update_rules %s\n' \
          "$status" "$last_success" "$now" "$rules" > "$tmp"
        if [ -w "${rpzMetrics}" ]; then
          ${pkgs.coreutils}/bin/cat "$tmp" > "${rpzMetrics}" || true
        fi
        rm -f "$tmp"
        exit "$rc"
      }
      trap finish EXIT

      curl -fsSL --max-time 300 --retry 2 -o "$new" ${blockUrl}

      if ! head -n 20 "$new" | grep -vE '^[;!]' | grep 'SOA' > /dev/null; then
        echo "refusing zone without SOA in its header" >&2
        exit 1
      fi

      rules=$(grep -c 'CNAME' "$new")
      if [ "$rules" -lt ${toString blockMinRules} ]; then
        echo "refusing zone with $rules rules, minimum is ${toString blockMinRules}" >&2
        exit 1
      fi

      chmod 0640 "$new"
      mv -f "$new" ${blockZone}
      unbound-control -s ${config.services.unbound.localControlSocketPath} auth_zone_reload rpz.ads.
      status=1
      last_success="$(${pkgs.coreutils}/bin/date +%s)"
      echo "activated $rules rules"
    '';
  };

  systemd.timers.unbound-rpz-update = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "45m";
      Persistent = true;
    };
  };

  systemd.services.unbound-rpz-metrics = {
    description = "Restore unbound RPZ metrics from the active zone";
    wantedBy = [ "multi-user.target" ];
    after = [ "unbound.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = config.services.unbound.user;
      Group = config.services.unbound.group;
    };
    script = ''
      set -euo pipefail
      [ -s "${rpzMetrics}" ] && exit 0
      [ -r ${blockZone} ] || exit 0
      last="$(${pkgs.coreutils}/bin/stat -c %Y ${blockZone})"
      rules="$(${pkgs.gnugrep}/bin/grep -c 'CNAME' ${blockZone} || true)"
      tmp="${rpzDir}/.unbound-rpz.prom.$$"
      printf '# HELP unbound_rpz_update_success 1 when the latest RPZ refresh activated a valid zone.\n# TYPE unbound_rpz_update_success gauge\nunbound_rpz_update_success 1\n# HELP unbound_rpz_update_last_success_timestamp_seconds Unix time of the last activated RPZ refresh.\n# TYPE unbound_rpz_update_last_success_timestamp_seconds gauge\nunbound_rpz_update_last_success_timestamp_seconds %s\n# HELP unbound_rpz_update_last_attempt_timestamp_seconds Unix time of the latest RPZ refresh attempt.\n# TYPE unbound_rpz_update_last_attempt_timestamp_seconds gauge\nunbound_rpz_update_last_attempt_timestamp_seconds %s\n# HELP unbound_rpz_update_rules Number of CNAME rules in the latest activated zone.\n# TYPE unbound_rpz_update_rules gauge\nunbound_rpz_update_rules %s\n' "$last" "$last" "$rules" > "$tmp"
      if [ -w "${rpzMetrics}" ]; then
        ${pkgs.coreutils}/bin/cat "$tmp" > "${rpzMetrics}"
      fi
      ${pkgs.coreutils}/bin/rm -f "$tmp"
    '';
  };

  systemd.tmpfiles.rules = [
    "d /var/lib/prometheus-node-textfile-collector 0755 root root -"
    "f ${rpzMetrics} 0644 ${config.services.unbound.user} ${config.services.unbound.group} -"
  ];

  users.groups.${tlsGroup}.members = [
    config.services.nginx.user
    config.services.unbound.user
  ];

  security.acme.certs."${tlsHost}" = {
    group = tlsGroup;
    reloadServices = [ "unbound" ];
    extraDomainNames = [ dohHost ];
  };

  systemd.services."acme-order-renew-${tlsHost}" = {
    wants = [ "nginx.service" ];
    after = [ "nginx.service" ];
  };
}

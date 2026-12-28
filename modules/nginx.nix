{
  lib,
  pkgs,
  config,
  user,
  ...
}:

let
  ipWhiteList = "/var/lib/nginx/ip_whitelist.conf";
  internalOnly = ''
    include ${ipWhiteList};
    deny all;
  '';
  # Sources that are allowed regardless of what DNS says. Shared by the tmpfiles
  # seed and the updater below so the boot-time whitelist and the steady-state
  # one cannot drift apart.
  staticAllows = [
    "allow 127.0.0.1;"
    "allow ${config.network.lanSubnet};"
  ];
  nginxJailIgnoreIp = [
    "127.0.0.1/8"
    "10.0.0.0/8"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "104.16.0.0/12"
    "173.245.48.0/20"
    "103.21.244.0/22"
    "103.22.200.0/22"
    "103.31.4.0/22"
    "141.101.64.0/18"
    "108.162.192.0/18"
    "190.93.240.0/20"
    "188.114.96.0/20"
    "197.234.240.0/22"
    "198.41.128.0/17"
    "162.158.0.0/15"
    "172.64.0.0/13"
    "131.0.72.0/22"
    "2400:cb00::/32"
    "2606:4700::/32"
    "2803:f800::/32"
    "2405:b500::/32"
    "2405:8100::/32"
    "2a06:98c0::/29"
    "2c0f:f248::/32"
  ];
  externalIpFile = config.services.external-ip.addressFile;
  fail2banIgnoreExternalIp = pkgs.writeShellScript "fail2ban-ignore-external-ip" ''
    [ -n "$1" ] || exit 1
    [ -r ${externalIpFile} ] || exit 1
    [ "$1" = "$(${pkgs.coreutils}/bin/cat ${externalIpFile})" ] || exit 1
  '';
in

{
  imports = [
    ./external-ip.nix
    ./zerossl.nix
  ];

  networking.firewall.allowedTCPPorts = [
    80
    443
    38264
  ];
  # Rotation was off, so access.log reached 300 MB / 742k lines since Oct 2025
  # and kept every leaked secret path in it indefinitely. Module defaults apply
  # (weekly, 26 kept, compressed, USR1 to reopen).
  services.logrotate.settings.nginx.enable = true;

  environment.etc."fail2ban/filter.d/nginx-404.conf".text = ''
    [Definition]
    failregex = ^<HOST> -.* "(GET|POST|HEAD).*HTTP.*" 404 .*$
    ignoreregex = ^<HOST> -[^"]*"(?:GET|POST|HEAD) [^?\s]+\.(css|png|jpg|jpeg|gif|ico|svg|woff|woff2|ttf|eot)(\?\S*)? HTTP
  '';

  environment.etc."fail2ban/filter.d/nginx-secret-probe.conf".text = ''
    [Definition]
    failregex = ^<HOST> -[^"]*"(GET|POST|HEAD) (\S*/\.(env|git/|aws/|ssh/|svn/|vscode/|claude/|anthropic/|DS_Store|config/|git-credentials|gitlab-ci\.yml|dev\.vars)\S*|/wp-admin/\S*|/wp-login\S*|/phpmyadmin\S*) HTTP[^"]*" \d+ 
    ignoreregex =
  '';

  services.fail2ban.jails = {
    nginx-botsearch.settings = {
      enabled = true;
      filter = "nginx-botsearch";
      logpath = "/var/log/nginx/access.log";
      backend = "auto";
      port = "http,https,38264";
      maxretry = 2;
      ignoreip = lib.concatStringsSep " " nginxJailIgnoreIp;
      ignorecommand = "${fail2banIgnoreExternalIp} <ip>";
    };
    nginx-scan-404.settings = {
      enabled = true;
      filter = "nginx-404";
      logpath = "/var/log/nginx/access.log";
      backend = "auto";
      maxretry = 5;
      findtime = 60;
      bantime = "5h";
      port = "http,https,38264";
      ignoreip = lib.concatStringsSep " " nginxJailIgnoreIp;
      ignorecommand = "${fail2banIgnoreExternalIp} <ip>";
    };
    nginx-secret-probe.settings = {
      enabled = true;
      filter = "nginx-secret-probe";
      logpath = "/var/log/nginx/access.log";
      backend = "auto";
      port = "http,https,38264";
      ignoreip = lib.concatStringsSep " " nginxJailIgnoreIp;
      ignorecommand = "${fail2banIgnoreExternalIp} <ip>";
      maxretry = 2;
      findtime = 600;
      bantime = "24h";
    };
  };

  services.nginx = {
    package = pkgs.nginxMainline;
    enable = true;
    recommendedGzipSettings = true;
    # recommendedOptimisation = true;
    recommendedProxySettings = true;
    recommendedTlsSettings = true;

    statusPage = true;
    clientMaxBodySize = "10G";
    commonHttpConfig = "
      sendfile on;
      tcp_nopush on;
      tcp_nodelay on;
    
      client_header_timeout 1s;
      client_body_timeout   10s;
      send_timeout          10s;
      keepalive_timeout     10s;
      keepalive_requests    100;
    ";
    appendHttpConfig = ''
      log_format full '$remote_addr - $remote_user [$time_local] "$request" '
                      '$status $body_bytes_sent "$http_referer" "$http_user_agent" '
                      '"$scheme://$host$request_uri" $request_length';

      access_log /var/log/nginx/access.log full;
      error_log /var/log/nginx/error.log;

      proxy_headers_hash_max_size 1024;
      proxy_headers_hash_bucket_size 128;
    '';
  };

  services.nginx.virtualHosts =
    let
      base = locations: {
        inherit locations;
        forceSSL = true;
        enableACME = true;
      };
      proxyLocation =
        {
          addr,
          extraConfig ? "",
          websockets ? false,
        }:
        {
          proxyPass = addr;
          extraConfig = extraConfig;
        }
        // lib.optionalAttrs websockets {
          proxyWebsockets = true;
        };
      internalLocation =
        {
          addr,
          extraConfig ? "",
          websockets ? false,
        }:
        proxyLocation {
          inherit addr websockets;
          extraConfig = internalOnly + extraConfig;
        };
      tlsVhost = vhost: vhost // { kTLS = true; };
      proxy =
        {
          addr,
          internal ? false,
          websockets ? false,
          locationExtraConfig ? "",
          ...
        }@args:
        tlsVhost (
          base {
            "/" = (if internal then internalLocation else proxyLocation) {
              inherit addr websockets;
              extraConfig = (lib.optionalString internal "error_page 403 @error404;\n") + locationExtraConfig;
            };
          }
          // (builtins.removeAttrs args [
            "addr"
            "internal"
            "websockets"
            "locationExtraConfig"
          ])
          // lib.optionalAttrs internal {
            extraConfig = ''
              location @error404 {
                return 404;
              }
            '';
          }
        );
      buer =
        { addr }:
        tlsVhost (
          (base {
            "/webhook/github" = proxyLocation {
              inherit addr;
              extraConfig = ''
                proxy_read_timeout 30s;
                proxy_send_timeout 30s;
              '';
            };
            "/ui" = {
              return = "302 /";
            };
            "/ui/" = {
              return = "302 /";
            };
            "/" = internalLocation {
              inherit addr;
              extraConfig = ''
                error_page 403 =404 @buer404;
              '';
            };
          })
          // {
            extraConfig = ''
              location @buer404 {
                return 404;
              }
            '';
          }
        );
      githubHookAcl = ''
        allow 9.234.106.48/28;
        allow 9.234.98.160/28;
        allow 9.234.98.176/28;
        allow 192.30.252.0/22;
        allow 185.199.108.0/22;
        allow 140.82.112.0/20;
        allow 143.55.64.0/20;
        allow 2a0a:a440::/29;
        allow 2606:50c0::/32;
        deny all;
      '';
      maksutHook =
        { addr }:
        tlsVhost (base {
          "/".return = "404";
          "/webhook/maksut-deploy" = proxyLocation {
            inherit addr;
            extraConfig = githubHookAcl + ''
              client_max_body_size 1m;
              proxy_read_timeout 30s;
              proxy_send_timeout 30s;
            '';
          };
        });
      prReview =
        { addr }:
        tlsVhost (base {
          "/".return = "404";
          "/hooks/pr-review" = proxyLocation {
            inherit addr;
            extraConfig = githubHookAcl + ''
              client_max_body_size 1m;
              proxy_read_timeout 30s;
              proxy_send_timeout 30s;
            '';
          };
        });
      # Sub Store: the UI and the whole admin API sit behind the IP whitelist,
      # but subscription links must stay reachable from anywhere -- clients fetch
      # them over mobile networks. Only the backend's /download/ route is public,
      # matched by shape (32-hex prefix) so the backend path itself stays out of
      # this repo; a wrong prefix just falls through to the SPA.
      subStore =
        { addr }:
        tlsVhost (base {
          # Plain 403, NOT the @error404 remap the other internal vhosts use:
          # the nginx-404 jail bans 5x404/60s for 5h at the firewall, and that
          # ban would also cut off the public /download/ links below. Hiding
          # the host is pointless here anyway -- its subscription URLs are
          # handed out publicly.
          "/" = internalLocation { inherit addr; };
          "~ ^/[0-9a-f]+/download/" = proxyLocation { inherit addr; };
        });
      llmGateway =
        { addr }:
        let
          proxyHeaders = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $remote_addr;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_set_header X-Forwarded-Host $host;
            proxy_set_header X-Forwarded-Server $hostname;
          '';
          apiLocation = (proxyLocation {
            inherit addr;
            extraConfig = ''
              proxy_read_timeout 300s;
              proxy_connect_timeout 10s;
              proxy_send_timeout 60s;
              proxy_buffer_size 16k;
              proxy_buffers 8 16k;
              proxy_busy_buffers_size 32k;
              ${proxyHeaders}
            '';
          }) // { recommendedProxySettings = false; };
          uiLocation = (internalLocation {
            inherit addr;
            extraConfig = proxyHeaders;
          }) // { recommendedProxySettings = false; };
          streamLocation = (proxyLocation {
            addr = "http://127.0.0.1:8098";
            extraConfig = ''
              proxy_http_version 1.1;
              proxy_set_header Upgrade $http_upgrade;
              proxy_set_header Connection "upgrade";
              proxy_set_header Authorization "";
              proxy_set_header Sec-WebSocket-Protocol "";
              proxy_buffering off;
              proxy_read_timeout 1h;
              proxy_send_timeout 1h;
              auth_request /_gigaam_auth;
            '';
          }) // { recommendedProxySettings = false; };
          authLocation = {
            extraConfig = ''
              internal;
              proxy_pass http://127.0.0.1:27015/v1/models;
              proxy_pass_request_body off;
              proxy_set_header Content-Length "";
              proxy_set_header Connection "";
              proxy_set_header Authorization $http_authorization;
              proxy_set_header Sec-WebSocket-Protocol "";
            '';
          };
        in
        tlsVhost (
          base (
            {
              "/" = apiLocation;
              "= /v1/audio/stream" = streamLocation;
              "= /_gigaam_auth" = authLocation;
            }
            // lib.genAttrs [ "/ui" "/litellm-asset-prefix/" "/login" "/sso/" ] (_: uiLocation)
          )
        );
      gachiRadio =
        { rewrite, rewritePlain }:
        {
          locations."/" = {
            proxyPass = "https://radio.gachibass.us.to";
            recommendedProxySettings = false;
            extraConfig = ''
              proxy_ssl_server_name on;
              proxy_ssl_name radio.gachibass.us.to;
              proxy_set_header Host radio.gachibass.us.to;
              proxy_set_header X-Real-IP $remote_addr;
              proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
              proxy_set_header X-Forwarded-Proto $scheme;

              proxy_set_header Accept-Encoding "";

              sub_filter_types
                application/javascript
                text/css
                application/json
                text/plain;

              sub_filter "https://radio.gachibass.us.to" "${rewrite}";
              sub_filter "http://radio.gachibass.us.to"  "${rewrite}";
              sub_filter "radio.gachibass.us.to"         "${rewritePlain}";

              sub_filter_once off;
            '';
          };

          locations."/fisting" = {
            proxyPass = "https://radio.gachibass.us.to/fisting";
            recommendedProxySettings = false;
            extraConfig = ''
              proxy_ssl_server_name on;
              proxy_ssl_name radio.gachibass.us.to;
              proxy_set_header Host radio.gachibass.us.to;
              proxy_set_header X-Real-IP $remote_addr;
              proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
              proxy_set_header X-Forwarded-Proto $scheme;

              proxy_http_version 1.1;
              proxy_set_header Connection "";

              proxy_buffering off;
              proxy_cache off;
              chunked_transfer_encoding on;

              send_timeout 30m;

              proxy_connect_timeout 10s;
              proxy_read_timeout    30m;
              proxy_send_timeout    30m;

              keepalive_timeout 30m;

              proxy_set_header Accept-Encoding "";
              proxy_intercept_errors off;
            '';
          };
        };
    in
    {
      "labile.cc" = proxy { addr = "http://127.0.0.1:7004"; };
      "dns.labile.cc" = {
        listen = [
          {
            addr = "0.0.0.0";
            port = 80;
          }
        ];
        serverName = "dns.labile.cc";
        useACMEHost = "labile.cc";
        locations."/" = {
          return = "404";
        };
      };
      "cache.labile.cc" = lib.recursiveUpdate (proxy { addr = "http://127.0.0.1:5000"; }) {
        kTLS = false;
      };
      "hook.labile.cc" = maksutHook { addr = "http://127.0.0.1:6551"; };
      "review.labile.cc" = prReview { addr = "http://127.0.0.1:6552"; };
      "maksut.labile.cc" = proxy { addr = "http://127.0.0.1:8090"; };
      "buer.labile.cc" = buer { addr = "http://127.0.0.1:6543"; };
      "llm.labile.cc" = llmGateway { addr = "http://127.0.0.1:27015"; };
      "local.labile.cc" = proxy { addr = "http://192.168.1.3:8080"; };
      "ma.labile.cc" = proxy {
        addr = "http://127.0.0.1:8095";
        internal = true;
        websockets = true;
      };
      "home.labile.cc" = proxy {
        addr = "http://127.0.0.1:8123";
        internal = true;
        websockets = true;
      };
      "proto.labile.cc" = proxy { addr = "http://127.0.0.1:51821"; };
      "mail.labile.cc" = proxy {
        addr = "http://127.0.0.1:7001";
        internal = true;
      };
      "autodiscover.labile.cc" = proxy { addr = "http://127.0.0.1:7001"; };
      "torrent.labile.cc" = proxy {
        addr = "http://127.0.0.1:7000";
        internal = true;
      };
      "vaultwarden.labile.cc" = proxy {
        addr = "http://127.0.0.1:7005";
        # internal = true;
      };
      "ip.labile.cc" = proxy { addr = "http://127.0.0.1:7006"; };
      "s.labile.cc" = {
        root = pkgs.lightshot-jumpscare;
        enableACME = true;
        forceSSL = true;
        kTLS = true;
      };
      "sub.labile.cc" = subStore { addr = "http://127.0.0.1:3001"; };
      "sync.labile.cc" = proxy {
        addr = "http://127.0.0.1:8384";
        internal = true;
      };
      "logs.labile.cc" = proxy {
        addr = "http://127.0.0.1:8008";
        internal = true;
        websockets = true;
      };
      "gachi-radio.labile.cc" =
        (gachiRadio {
          rewrite = "https://gachi-radio.labile.cc";
          rewritePlain = "gachi-radio.labile.cc";
        })
        // {
          enableACME = true;
          forceSSL = true;
        };
      "gachi-radio-38264" =
        (gachiRadio {
          rewrite = "http://$host:38264";
          rewritePlain = "$host:38264";
        })
        // {
          listen = [
            {
              addr = "0.0.0.0";
              port = 38264;
            }
          ];
          serverName = "_";
        };
      "_" = {
        listen = [
          {
            addr = "0.0.0.0";
            port = 80;
          }
        ];
        serverName = "_";
        locations = {
          "/" = {
            return = "301 $scheme://labile.cc$request_uri";
          };
        };
      };
    };

  # systemd-tmpfiles seeds the whitelist before nginx first starts. The separator
  # must reach it as the two characters `\n`, which it expands itself: a real
  # newline splits the rule and the remainder is rejected with `Unknown modifiers
  # in command: allow`, leaving a localhost-only whitelist that locks out the LAN.
  systemd.tmpfiles.rules = [
    "f ${ipWhiteList} 0644 nginx nginx - ${lib.concatStringsSep "\\n" staticAllows}"
    "a+ /var/log/nginx - - - - u:${user.name}:r-x,d:u:${user.name}:r-x"
    "a+ /var/log/nginx/* - - - - u:${user.name}:r--"
  ];

  services.external-ip.reloadUnits = [ "updateNginxIP.service" ];

  systemd.services.updateNginxIP = {
    description = "Update Nginx IP whitelist from the published external IP";
    after = [
      "external-ip.service"
      "nginx.service"
    ];
    wants = [
      "external-ip.service"
      "nginx.service"
    ];
    wantedBy = [ "multi-user.target" ];
    script = ''
      set -euo pipefail
      MY_IP=""
      if [ -r ${externalIpFile} ]; then
        MY_IP=$(${pkgs.gnugrep}/bin/grep -m1 -E '^[0-9]+(\.[0-9]+){3}$' ${externalIpFile} || true)
      fi
      if [ -z "$MY_IP" ]; then
        if [ -s ${ipWhiteList} ]; then
          echo "external IP is not available; keeping the current whitelist" >&2
          exit 0
        fi
        echo "external IP is not available; seeding the static entries only" >&2
      fi
      WANTED=$(
        ${lib.concatMapStringsSep "; " (a: "echo '${a}'") staticAllows}
        if [ -n "$MY_IP" ]; then echo "allow $MY_IP/32;"; fi
      )
      if [ "$WANTED" = "$(${pkgs.coreutils}/bin/cat ${ipWhiteList} 2>/dev/null || true)" ]; then
        exit 0
      fi
      printf '%s\n' "$WANTED" > ${ipWhiteList}
      ${pkgs.systemd}/bin/systemctl try-reload-or-restart --no-block nginx
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "root";
    };
  };

  systemd.services.nginx = {
    after = [
      "dnsmasq.service"
      "network-online.target"
    ];
    wants = [
      "dnsmasq.service"
      "network-online.target"
    ];
    unitConfig = {
      StartLimitIntervalSec = lib.mkForce 1800;
      StartLimitBurst = 150;
    };
  };
}

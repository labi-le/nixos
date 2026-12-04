{ config, pkgs, lib, ... }:

let
  smartctlCfg = config.services.prometheus.exporters.smartctl;

  smartctlDeviceScript = pkgs.writeShellScript "smartctl-exporter-devices" ''
    set -euo pipefail
    export LC_ALL=C

    declare -A best_path
    declare -A best_tier

    while IFS= read -r name; do
      case "$name" in
        *-part*) continue ;;
      esac

      entry="/dev/disk/by-id/$name"
      target="$("${pkgs.coreutils}/bin/readlink" -f "$entry")" || continue

      case "$name" in
        nvme-nvme.*|nvme-eui.*) tier=4 ;;
        ata-*_1|nvme-*_1) tier=5 ;;
        ata-*|nvme-*) tier=1 ;;
        wwn-*) tier=2 ;;
        usb-*|scsi-*) tier=3 ;;
        *)
          echo "smartctl-exporter-devices: skipping $name -> $target (unrecognized by-id alias family, no SMART tier assigned)" >&2
          continue
          ;;
      esac

      current="''${best_tier[$target]:-9}"
      if (( tier < current )); then
        best_tier[$target]=$tier
        best_path[$target]=$entry
      fi
    done < <("${pkgs.coreutils}/bin/ls" -1 "/dev/disk/by-id" 2>/dev/null | "${pkgs.coreutils}/bin/sort" || true)

    if (( ''${#best_path[@]} == 0 )); then
      echo "smartctl-exporter-devices: no disks found under /dev/disk/by-id, refusing to start with zero monitored devices" >&2
      exit 1
    fi

    readarray -t sorted_devices < <(printf '%s\n' "''${best_path[@]}" | "${pkgs.coreutils}/bin/sort")

    device_args=()
    for path in "''${sorted_devices[@]}"; do
      device_args+=("--smartctl.device=$path")
    done

    exec "${pkgs.prometheus-smartctl-exporter}/bin/smartctl_exporter" \
      "--web.listen-address=${smartctlCfg.listenAddress}:${toString smartctlCfg.port}" \
      "--smartctl.interval=${smartctlCfg.maxInterval}" \
      ${lib.escapeShellArgs smartctlCfg.extraFlags} \
      "''${device_args[@]}"
  '';

  smartctlUnit = "prometheus-smartctl-exporter.service";

  smartctlDispatchScript = pkgs.writeShellScript "smartctl-exporter-dispatch" ''
    set -euo pipefail

    state="$("${pkgs.systemd}/bin/systemctl" show --property=ActiveState --value "${smartctlUnit}")"

    case "$state" in
      failed)
        "${pkgs.systemd}/bin/systemctl" reset-failed "${smartctlUnit}"
        "${pkgs.systemd}/bin/systemctl" start --no-block "${smartctlUnit}"
        ;;
      active|activating|reloading)
        "${pkgs.systemd}/bin/systemctl" try-restart --no-block "${smartctlUnit}"
        ;;
      *)
        ;;
    esac
  '';
in
{
  age.secrets.grafana = {
    file = ../secrets/grafana.age;
    owner = "grafana";
    group = "grafana";
    mode = "0400";
  };

  age.secrets.grafana-renderer-token = {
    file = ../secrets/grafana-renderer-token.age;
  };

  systemd.services.grafana-image-renderer.serviceConfig.EnvironmentFile = [
    config.age.secrets.grafana-renderer-token.path
  ];

  systemd.services.grafana.serviceConfig.EnvironmentFile = [
    config.age.secrets.grafana-renderer-token.path
  ];

  services.grafana-image-renderer = {
    enable = true;
    provisionGrafana = true;
  };

  services.grafana = {
    enable = true;
    settings = {
      server = {
        http_addr = "127.0.0.1";
        http_port = 8008;
        serve_from_sub_path = true;
        domain = "logs.labile.cc";
      };
      analytics.reporting_enabled = false;
      security.secret_key = "$__file{${config.age.secrets.grafana.path}}";
      database.query_retries = 3;
      rendering.renderer_token = "$__env{AUTH_TOKEN}";
    };
    provision = {
      enable = true;
      datasources.settings = {
        # Grafana 13's datasource provisioner cannot CHANGE the uid of an
        # already-provisioned datasource. Once a datasource exists with its
        # generated uid, adding a fixed `uid` below makes provisioning abort with
        # `Datasource provisioning error: data source not found`, crashing grafana
        # on every boot (start-limit-hit). Deleting it first lets it be recreated
        # with the stable uid; this is idempotent (delete is a no-op when absent)
        # and self-heals any future uid change. Safe for both: no dashboard here
        # references either datasource by uid -- they select it through a
        # `${datasource}` template variable or by name.
        deleteDatasources = [
          {
            name = "Prometheus";
            orgId = 1;
          }
          {
            name = "Loki";
            orgId = 1;
          }
        ];
        datasources = [
          {
            name = "Prometheus";
            # Stable uid so the provisioned re-auth alert can target Prometheus
            # (see modules/monitoring/tidal-syncer.nix). A provisioned alert rule
            # must name a real datasourceUid: it cannot resolve one by name or
            # fall back to the default, and a wrong uid stops grafana starting.
            uid = "prometheus";
            type = "prometheus";
            access = "proxy";
            url = "http://127.0.0.1:${toString config.services.prometheus.port}";
            isDefault = true;
          }
          {
            name = "Loki";
            # Stable uid so provisioned alert rules can target this datasource by
            # uid (see modules/monitoring/tidal-syncer.nix). Without it Grafana
            # assigns a random uid the rules cannot reference.
            uid = "loki";
            type = "loki";
            access = "proxy";
            url = "http://127.0.0.1:3100";
          }
        ];
      };
      dashboards.settings = {
        apiVersion = 1;
        providers = [
          {
            name = "system";
            type = "file";
            disableDeletion = true;
            folder = "system";
            options = {
              foldersFromFilesStructure = false;
              path = pkgs.runCommand "grafana-system-dashboards" { nativeBuildInputs = [ pkgs.jq ]; } ''
                mkdir -p $out
                jq 'del(.__inputs, .__requires)' \
                  ${./monitoring/dashboards/node-exporter-full.json} \
                  > $out/node-exporter-full.json
              '';
            };
          }
          {
            name = "storage";
            type = "file";
            disableDeletion = true;
            folder = "storage";
            options = {
              foldersFromFilesStructure = false;
              path = pkgs.runCommand "grafana-storage-dashboards" { nativeBuildInputs = [ pkgs.jq ]; } ''
                mkdir -p $out
                sed 's/''${DS_PROMETHEUS}/prometheus/g' \
                  ${./monitoring/dashboards/smartctl-exporter.json} \
                  | jq 'del(.__inputs, .__requires)' > $out/smartctl-exporter.json
                jq 'del(.__inputs, .__requires)' \
                  ${./monitoring/dashboards/zfs.json} \
                  > $out/zfs.json
              '';
            };
          }
          {
            name = "litellm";
            type = "file";
            disableDeletion = true;
            folder = "litellm";
            options = {
              foldersFromFilesStructure = false;
              path = pkgs.runCommand "grafana-litellm-dashboards" { nativeBuildInputs = [ pkgs.jq ]; } ''
                mkdir -p $out
                jq 'del(.__inputs, .__requires)' \
                  ${./monitoring/dashboards/litellm-limits.json} \
                  > $out/litellm-limits.json
              '';
            };
          }
          {
            name = "pr-review";
            type = "file";
            disableDeletion = true;
            folder = "pr-review";
            options = {
              foldersFromFilesStructure = false;
              path = pkgs.runCommand "grafana-pr-review-dashboards" { nativeBuildInputs = [ pkgs.jq ]; } ''
                mkdir -p $out
                jq 'del(.__inputs, .__requires)' \
                  ${./monitoring/dashboards/pr-review.json} \
                  > $out/pr-review.json
              '';
            };
          }
          {
            name = "fail2ban";
            type = "file";
            disableDeletion = true;
            folder = "fail2ban";
            options = {
              foldersFromFilesStructure = false;
              path = pkgs.runCommand "grafana-fail2ban-dashboards" { nativeBuildInputs = [ pkgs.jq ]; } ''
                mkdir -p $out
                jq 'del(.__inputs, .__requires)' \
                  ${./monitoring/dashboards/fail2ban.json} \
                  > $out/fail2ban.json
              '';
            };
          }
          {
            name = "nginx";
            type = "file";
            disableDeletion = true;
            folder = "nginx";
            options = {
              foldersFromFilesStructure = false;
              path = pkgs.runCommand "grafana-nginx-dashboards" { nativeBuildInputs = [ pkgs.jq ]; } ''
                mkdir -p $out
                jq 'del(.__inputs, .__requires)' \
                  ${./monitoring/dashboards/nginx.json} \
                  > $out/nginx.json
              '';
            };
          }
        ];
      };
    };
  };

  services.prometheus = {
    port = 3020;
    enable = true;
    retentionTime = "365d";

    exporters = {
      fail2ban = {
        enable = true;
        port = 9191;
      };
      node = {
        port = 3021;
        enabledCollectors = [
          "systemd"
          "hwmon"
          "cpu"
          "meminfo"
          "netdev"
          "diskstats"
          "filesystem"
          "loadavg"
          "stat"
          "uname"
          "vmstat"
          "time"
          "zfs"
        ];
        extraFlags = [
          "--collector.systemd.enable-restarts-metrics"
          "--collector.textfile.directory=/var/lib/prometheus-node-textfile-collector"
        ];
        enable = true;
      };
      smartctl = {
        enable = true;
        port = 9634;
        maxInterval = "30s";
      };
      nginx = {
        enable = true;
      };
      zfs = {
        enable = true;
        port = 9134;
        pools = [ "data" ];
      };
      process = {
        enable = true;
        port = 9256;
        extraFlags = [ "-threads=false" ];
        settings.process_names = [
          {
            name = "{{.Comm}}";
            cmdline = [ ".+" ];
          }
        ];
      };
    };

    scrapeConfigs = [
      {
        job_name = "fail2ban";
        static_configs = [
          {
            targets = [
              "127.0.0.1:${toString config.services.prometheus.exporters.fail2ban.port}"
            ];
          }
        ];
      }
      {
        job_name = "nodes";
        static_configs = [
          {
            targets = [ "127.0.0.1:${toString config.services.prometheus.exporters.node.port}" ];
          }
        ];
      }
      {
        job_name = "nginx";
        static_configs = [
          {
            targets = [ "127.0.0.1:${toString config.services.prometheus.exporters.nginx.port}" ];
          }
        ];
      }
      {
        job_name = "smartctl";
        static_configs = [
          {
            targets = [
              "127.0.0.1:${toString config.services.prometheus.exporters.smartctl.port}"
            ];
          }
        ];
      }
      {
        job_name = "zfs";
        static_configs = [
          {
            targets = [
              "127.0.0.1:${toString config.services.prometheus.exporters.zfs.port}"
            ];
          }
        ];
      }
      {
        job_name = "process";
        static_configs = [
          {
            targets = [
              "127.0.0.1:${toString config.services.prometheus.exporters.process.port}"
            ];
          }
        ];
      }
    ];
  };

  fileSystems."/var/lib/prometheus2" = {
    device = "/hdd4tb/prometheus";
    fsType = "none";
    options = [
      "bind"
      "nofail"
      "x-systemd.requires-mounts-for=/hdd4tb"
    ];
  };

  systemd.services.prometheus.unitConfig = {
    RequiresMountsFor = [ "/var/lib/prometheus2" ];
    AssertPathIsMountPoint = "/var/lib/prometheus2";
    PartOf = [ "hdd4tb.mount" ];
  };

  systemd.services.prometheus-smartctl-exporter.serviceConfig.ExecStart = lib.mkForce "${smartctlDeviceScript}";
  systemd.services.prometheus-smartctl-exporter.startLimitIntervalSec = 60;
  systemd.services.prometheus-smartctl-exporter.startLimitBurst = 50;

  assertions = [
    {
      assertion = smartctlCfg.devices == [ ] && !(lib.any (e: e == "--smartctl.device" || lib.hasPrefix "--smartctl.device=" e) smartctlCfg.extraFlags);
      message = "services.prometheus.exporters.smartctl.devices and extraFlags entries starting with --smartctl.device= (or the bare --smartctl.device argument form) are both ignored: modules/grafana.nix overrides ExecStart with a by-id autodiscovery wrapper (see docs/smartctl-exporter.md). Unset devices, drop the --smartctl.device extraFlags entry, and edit smartctlDeviceScript's tier logic in modules/grafana.nix instead.";
    }
  ];

  # /dev/nvme* is root:root 0600, so the unprivileged smartctl exporter cannot
  # read NVMe SMART even with CAP_SYS_RAWIO; the nixpkgs module reserves the
  # smartctl-exporter-access group for exactly this handover.
  services.udev.extraRules = ''
    SUBSYSTEM=="nvme", KERNEL=="nvme[0-9]*", GROUP="smartctl-exporter-access", MODE="0660"
    ACTION=="add", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", KERNEL!="loop*", KERNEL!="zram*", KERNEL!="dm-*", KERNEL!="sr*", KERNEL!="md*", KERNEL!="zd*", RUN+="${smartctlDispatchScript}"
  '';

  # udev only applies rules to future events, so the rule above leaves the
  # already-present node at its old ownership until a reboot; re-triggering it
  # on activation makes a switch enough.
  system.activationScripts.nvmeSmartAccess.text = ''
    ${pkgs.systemd}/bin/udevadm trigger --subsystem-match=nvme --action=add
  '';

  systemd.services.prometheus-zfs-exporter.serviceConfig.DeviceAllow = [ "/dev/zfs rw" ];

  services.loki = {
    enable = true;
    configuration = {
      auth_enabled = false;

      server = {
        http_listen_port = 3100;
      };

      common = {
        path_prefix = "/var/lib/loki";
        storage = {
          filesystem = {
            chunks_directory = "/var/lib/loki/chunks";
            rules_directory = "/var/lib/loki/rules";
          };
        };
        replication_factor = 1;
        ring = {
          instance_addr = "127.0.0.1";
          kvstore = {
            store = "inmemory";
          };
        };
      };

      schema_config = {
        configs = [
          {
            from = "2024-03-23";
            store = "tsdb";
            object_store = "filesystem";
            schema = "v13";
            index = {
              prefix = "tsdb_";
              period = "24h";
            };
          }
        ];
      };

      compactor = {
        working_directory = "/var/lib/loki/compactor";
        retention_enabled = true;
        delete_request_store = "filesystem";
      };

      query_scheduler = {
        max_outstanding_requests_per_tenant = 2048;
      };

      limits_config = {
        ingestion_rate_mb = 32;
        ingestion_burst_size_mb = 64;
        max_streams_per_user = 10000;
        retention_period = "2160h";
      };
    };
  };

  # Grafana Alloy ships logs into Loki so they are viewable/greppable in Grafana.
  # (services.promtail was removed in NixOS 26.05 — Alloy is the supported replacement.)
  # Five sources feed a single loki.write sink:
  #   - nginx/angie access+error files    -> job="nginx"   (see modules/nginx.nix)
  #   - docker container stdout/stderr    -> job="docker"  (label container=<name>)
  #   - fail2ban (logs to SYSLOG=journal) -> job="fail2ban"
  #   - frp-server (journal)                 -> job="frp"
  #   - pr-review-hook (journal)             -> job="pr-review"
  services.alloy.enable = true;

  environment.etc."alloy/config.alloy".text = ''
    // nginx/angie writes /var/log/nginx/{access,error}.log (logrotate disabled, so the
    // files grow unbounded — tail_from_end avoids re-ingesting the whole backlog on start).
    local.file_match "nginx" {
      path_targets = [
        { __path__ = "/var/log/nginx/access.log", job = "nginx", logtype = "access" },
        { __path__ = "/var/log/nginx/error.log",  job = "nginx", logtype = "error"  },
      ]
    }

    loki.source.file "nginx" {
      targets       = local.file_match.nginx.targets
      forward_to    = [loki.process.nginx.receiver]
      tail_from_end = true
    }

    loki.process "nginx" {
      forward_to = [loki.write.local.receiver]

      stage.replace {
        expression = "([?][^ ]*)"
        replace    = "?redacted"
      }
    }

    // Docker: discover running containers via the daemon socket and read their logs
    // through the Docker API (works regardless of a container's log-driver).
    discovery.docker "containers" {
      host = "unix:///var/run/docker.sock"
    }

    // Expose the container name (strip Docker's leading "/") as the `container` label.
    discovery.relabel "containers" {
      targets = discovery.docker.containers.targets

      rule {
        source_labels = ["__meta_docker_container_name"]
        regex         = "/(.*)"
        target_label  = "container"
      }
    }

    loki.source.docker "containers" {
      host       = "unix:///var/run/docker.sock"
      targets    = discovery.relabel.containers.output
      labels     = { job = "docker" }
      forward_to = [loki.write.local.receiver]
    }

    // fail2ban logs to SYSLOG, which under systemd lands in the journal tagged with
    // its unit; read just that unit so bans/unbans are greppable.
    loki.source.journal "fail2ban" {
      matches    = "_SYSTEMD_UNIT=fail2ban.service"
      labels     = { job = "fail2ban" }
      forward_to = [loki.write.local.receiver]
    }

    // frp-server logs to the journal; ship its unit so the frp connection-loss alert
    // (modules/monitoring/frp.nix) can see the tunnel-drop error lines.
    loki.source.journal "frp" {
      matches    = "_SYSTEMD_UNIT=frp-server.service"
      labels     = { job = "frp" }
      forward_to = [loki.write.local.receiver]
    }

    // The pull-request reviewer logs attempt outcomes and run summaries to the
    // journal; ship its unit so the PR review dashboard shows them next to the
    // retry metrics.
    loki.source.journal "pr_review" {
      matches    = "_SYSTEMD_UNIT=pr-review-hook.service"
      labels     = { job = "pr-review" }
      forward_to = [loki.write.local.receiver]
    }

    loki.write "local" {
      endpoint {
        url = "http://127.0.0.1:3100/loki/api/v1/push"
      }
    }
  '';

  # Alloy runs as a systemd DynamicUser, so it must join the group owning each source or
  # it silently reads nothing (no error, zero log lines). NixOS concatenates this with the
  # module's default ["systemd-journal"], yielding ["systemd-journal" "nginx" "docker"]:
  #   systemd-journal -> read the journal (fail2ban, frp-server)
  #   nginx           -> read 0640 nginx:nginx files in the 0750 nginx:nginx log dir
  #   docker          -> read /var/run/docker.sock
  systemd.services.alloy.serviceConfig.SupplementaryGroups = [
    "nginx"
    "docker"
  ];
}

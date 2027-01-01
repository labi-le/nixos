{
  config,
  lib,
  pkgs,
  user,
  ...
}:
let
  catalog = import ./models { inherit lib; };

  configYaml = (pkgs.formats.yaml { }).generate "litellm-config.yaml" (
    import ./config.nix { inherit catalog; }
  );

  dbEnv = config.age.secrets.litellm-db-env.path;

  zenGroupsJson = pkgs.writeText "litellm-zen-groups.json" (builtins.toJSON catalog.zenGroupNames);

  tokenharborGroupsJson = pkgs.writeText "litellm-tokenharbor-groups.json" (builtins.toJSON catalog.tokenharborGroupNames);

  runtimeEntrypoint = pkgs.writeTextFile {
    name = "litellm-runtime-entrypoint.sh";
    executable = true;
    text = ''
      #!/bin/sh
      set -e
      python3 /app/runtime_config.py \
        --base /app/config.yaml \
        --state-dir /tmp/litellm \
        --out /tmp/litellm-config.yaml
      exec litellm --config /tmp/litellm-config.yaml --port 4000
    '';
  };
in

{
  age.secrets.opencode-go-pool-env = {
    file = ../../secrets/opencode-go-pool-env.age;
    mode = "0400";
  };

  age.secrets.tokenharbor-pool-env = {
    file = ../../secrets/tokenharbor-pool-env.age;
    mode = "0400";
  };

  age.secrets.xiaomi-mimo-env = {
    file = ../../secrets/xiaomi-mimo-env.age;
    mode = "0400";
  };

  age.secrets.litellm-db-env = {
    file = ../../secrets/litellm-db-env.age;
    mode = "0400";
  };

  environment.systemPackages = [ (pkgs.callPackage ./litellm-key.nix { }) ];

  systemd.tmpfiles.rules = [
    "d /var/lib/litellm-db 0700 999 999 -"
    "d /var/lib/litellm-chatgpt 0700 0 0 -"
    "d /var/lib/litellm-price-sync 0700 0 0 -"
    "d /tmp/litellm 0755 0 0 -"
    "R /var/lib/litellm-free-probe"
    "r /var/lib/prometheus-node-textfile-collector/litellm-free-probe.prom"
  ];

  virtualisation.oci-containers.backend = "docker";
  virtualisation.oci-containers.containers = {
    litellm-db = {
      image = "postgres:17@sha256:1b1eb5b6a5814539681da4115da7c68dba070af277f94e0a771b05d3b2ff4b3a";
      environment = {
        POSTGRES_USER = "litellm";
        POSTGRES_DB = "litellm";
        TZ = ":/etc/localtime-host";
      };
      environmentFiles = [ dbEnv ];
      volumes = [
        "/var/lib/litellm-db:/var/lib/postgresql/data"
        "/etc/localtime:/etc/localtime-host:ro"
      ];
      networks = [ "litellm" ];
      log-driver = "journald";
    };
    litellm = {
      image = "ghcr.io/berriai/litellm@sha256:a9c487ffaaa8f941fde76ddedb7535e258a1b9468190e8fdecf1127e39c455c2";
      environmentFiles = [
        config.age.secrets.litellm-env.path
        config.age.secrets.opencode-go-pool-env.path
        config.age.secrets.tokenharbor-pool-env.path
        config.age.secrets.xiaomi-mimo-env.path
        config.age.secrets.byesu-env.path
        dbEnv
      ]
      ++ lib.optional (config.services ? stt) config.age.secrets.naberius-env.path
      ++ lib.optional (config.services ? tts) config.age.secrets.tts-env.path;
      environment = {
        PYTHONPATH = "/app";
        LITELLM_WORKER_STARTUP_HOOKS = "opencode_go_usage:install_usage_route,tokenharbor_usage:install_tokenharbor_usage,opencode_session:install_session_forwarder,pool_affinity:install_pool_affinity,reasoning_params:install_reasoning_effort_params,stream_gate:install_stream_gate,stream_cost:install_stream_cost,byesu_provider:install_byesu_provider,chatgpt_guard:install_chatgpt_guard,tts_sampling:install_tts_sampling_params,stt_response:install_stt_response";
        OPENCODE_USAGE_LIMIT_PERCENT = "100";
        TZ = ":/etc/localtime-host";
      };
      volumes = [
        "/etc/localtime:/etc/localtime-host:ro"
        "${configYaml}:/app/config.yaml:ro"
        "${./runtime-config.py}:/app/runtime_config.py:ro"
        "${runtimeEntrypoint}:/app/docker/prod_entrypoint.sh:ro"
        "/tmp/litellm:/tmp/litellm:ro"
        "${./opencode-usage.py}:/app/opencode_go_usage.py:ro"
        "${./tokenharbor-usage.py}:/app/tokenharbor_usage.py:ro"
        "${./opencode-session.py}:/app/opencode_session.py:ro"
        "${./pool-affinity.py}:/app/pool_affinity.py:ro"
        "${./reasoning-params.py}:/app/reasoning_params.py:ro"
        "${./tts-sampling.py}:/app/tts_sampling.py:ro"
        "${./stt-response.py}:/app/stt_response.py:ro"
        "${./stream-gate.py}:/app/stream_gate.py:ro"
        "${./stream-cost.py}:/app/stream_cost.py:ro"
        "${./byesu-provider.py}:/app/byesu_provider.py:ro"
        "${./chatgpt-guard.py}:/app/chatgpt_guard.py:ro"
        "/var/lib/litellm-chatgpt:/root/.config/litellm/chatgpt"
      ];
      extraOptions = [
        "--add-host=host.docker.internal:host-gateway"
        "--dns=${config.network.lanGateway}"
      ];
      ports = [ "127.0.0.1:27015:4000" ];
      networks = [ "litellm" ];
      dependsOn = [ "litellm-db" ];
      log-driver = "journald";
      cmd = [
        "--config"
        "/app/config.yaml"
        "--port"
        "4000"
      ];
    };
  };

  systemd.services."docker-network-litellm" = {
    path = [ pkgs.docker ];
    after = [
      "docker.service"
      "network-online.target"
    ];
    wants = [
      "docker.service"
      "network-online.target"
    ];
    requires = [ "docker.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = "docker network inspect litellm >/dev/null 2>&1 || docker network create litellm";
    wantedBy = [ "multi-user.target" ];
  };

  systemd.services."docker-litellm-db" = {
    after = [ "docker-network-litellm.service" ];
    requires = [ "docker-network-litellm.service" ];
  };

  systemd.services."docker-litellm" = {
    after = [ "docker-network-litellm.service" ];
    requires = [ "docker-network-litellm.service" ];
    serviceConfig = {
      Restart = lib.mkOverride 90 "always";
      RestartSec = lib.mkOverride 90 "5s";
    };
  };

  systemd.services.litellm-byesu-rosters = {
    description = "Snapshot the byesu model roster into the runtime litellm catalog";
    before = [ "docker-litellm.service" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    path = [
      pkgs.docker
    ];
    serviceConfig = {
      Type = "oneshot";
    };
    script = ''
      exec ${pkgs.python3}/bin/python3 ${./byesu-rosters.py} \
        --env-file ${config.age.secrets.byesu-env.path}
    '';
  };

  systemd.timers.litellm-byesu-rosters = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/15";
      Persistent = true;
    };
  };

  systemd.services.litellm-price-sync = {
    description = "Sync the OpenCode Go prices and free models into the runtime litellm catalog";
    after = [ "docker-litellm.service" ];
    wantedBy = [ "multi-user.target" ];
    path = [
      pkgs.coreutils
      pkgs.docker
    ];
    serviceConfig = {
      Type = "oneshot";
      MemoryHigh = "8G";
      MemoryMax = "10G";
      MemorySwapMax = 0;
    };
    script = ''
      exec ${pkgs.python3}/bin/python3 ${./sync-prices.py} \
        --repo ${config.users.users.${user.name}.home}/nix \
        --groups ${zenGroupsJson} \
        --apply --metric
    '';
  };

  systemd.timers.litellm-price-sync = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "30min";
      Persistent = true;
    };
  };

  systemd.services.litellm-limits-exporter = {
    description = "Publish provider-side API limits (OpenCode Go, Token Harbor pools, ChatGPT Codex) as Prometheus metrics";
    after = [ "docker-litellm.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
    };
    script = ''
      exec ${pkgs.python3}/bin/python3 ${./limits-exporter.py}
    '';
  };

  systemd.timers.litellm-limits-exporter = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5";
      RandomizedDelaySec = "30s";
    };
  };

  systemd.services.litellm-pool-tokens-exporter = {
    description = "Publish OpenCode Go pool token spend for today and this month as Prometheus metrics";
    after = [ "docker-litellm-db.service" ];
    requires = [ "docker-litellm-db.service" ];
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.docker ];
    serviceConfig = {
      Type = "oneshot";
    };
    script = ''
      exec ${pkgs.python3}/bin/python3 ${./pool-tokens-exporter.py} \
        --groups ${zenGroupsJson} \
        --tokenharbor-groups ${tokenharborGroupsJson}
    '';
  };

  systemd.timers.litellm-pool-tokens-exporter = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5";
      RandomizedDelaySec = "30s";
    };
  };

  systemd.services.litellm-db-retention = {
    description = "Delete LiteLLM spend log rows older than 31 days";
    after = [ "docker-litellm-db.service" ];
    requires = [ "docker-litellm-db.service" ];
    path = [ pkgs.docker ];
    serviceConfig = {
      Type = "oneshot";
    };
    script = ''
      set -euo pipefail
      docker exec litellm-db psql -U litellm -d litellm -v ON_ERROR_STOP=1 \
        -c "DELETE FROM \"LiteLLM_SpendLogs\" WHERE \"startTime\" < now() - interval '31 days';" \
        -c "UPDATE \"LiteLLM_SpendLogs\" SET proxy_server_request = '{}'::jsonb, messages = '{}'::jsonb, response = '{}'::jsonb WHERE \"startTime\" < now() - interval '7 days' AND (proxy_server_request != '{}'::jsonb OR messages != '{}'::jsonb OR response != '{}'::jsonb);"
    '';
  };

  systemd.timers.litellm-db-retention = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "30min";
      Persistent = true;
    };
  };

  systemd.services.litellm-db-backup = {
    description = "Dump the litellm Postgres database to /hdd4tb and keep seven days";
    after = [ "docker-litellm-db.service" ];
    requires = [ "docker-litellm-db.service" ];
    path = [
      pkgs.coreutils
      pkgs.docker
    ];
    serviceConfig = {
      Type = "oneshot";
      UMask = "0077";
    };
    unitConfig.RequiresMountsFor = [ "/hdd4tb" ];
    script = ''
      set -euo pipefail
      dir=/hdd4tb/backups/litellm
      mkdir -p "$dir"
      out="$dir/litellm-$(date +%Y%m%d).dump"
      tmp="$out.tmp"
      rm -f "$tmp"
      docker exec litellm-db pg_dump -U litellm -d litellm -Fc > "$tmp"
      mv -f "$tmp" "$out"
      find "$dir" -maxdepth 1 -type f -name 'litellm-*.dump' -mtime +7 -delete
    '';
  };

  systemd.timers.litellm-db-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "30min";
      Persistent = true;
    };
  };

  systemd.services.litellm-chatgpt-token = {
    description = "Keep the ChatGPT OAuth token litellm stores usable";
    after = [ "docker-litellm.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
    };
    script = ''
      exec ${pkgs.python3}/bin/python3 ${./chatgpt-token.py}
    '';
  };

  systemd.services.litellm-chatgpt-login = {
    description = "Sign litellm in to ChatGPT with a device code";
    after = [ "docker-litellm.service" ];
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "20min";
    };
    script = ''
      exec ${pkgs.python3}/bin/python3 ${./chatgpt-token.py} --login
    '';
  };

  systemd.timers.litellm-chatgpt-token = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5";
      RandomizedDelaySec = "30s";
    };
  };
}

{
  config,
  lib,
  pkgs,
  user,
  ...
}:

let
  cfg = config.services.pr-review;

  runner = pkgs.writeShellApplication {
    name = "pr-review-run";
    runtimeInputs = with pkgs; [
      bubblewrap
      coreutils
      curl
      git
      gnutar
      jq
      maki
      util-linux
    ];
    text = builtins.readFile ./review.sh;
  };

  sweep = pkgs.writeShellApplication {
    name = "pr-review-sweep";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      jq
      python3
      util-linux
    ];
    text = builtins.readFile ./sweep.sh;
  };

  commonEnv = {
    PR_REVIEW_STATE_DIR = cfg.stateDir;
    PR_REVIEW_LLM_ENV = config.age.secrets.pr-review-llm-env.path;
    PR_REVIEW_MODEL = cfg.model;
    MAKI_ALWAYS_THINKING = cfg.thinkingEffort;
    PR_REVIEW_REPOS = lib.concatStringsSep " " cfg.repositories;
    PR_REVIEW_PROMPT = "${./prompt.md}";
    PR_REVIEW_TIMEOUT = toString cfg.timeoutSeconds;
    PR_REVIEW_MAX_TURNS = toString cfg.maxTurns;
    PR_REVIEW_CONCURRENCY = toString cfg.concurrency;
    PR_REVIEW_PORT = toString cfg.port;
  };

  hookTemplate = pkgs.writeText "pr-review-hooks.json" (
    builtins.toJSON [
      {
        id = "pr-review";
        execute-command = "${runner}/bin/pr-review-run";
        command-working-directory = cfg.stateDir;
        pass-arguments-to-command = [
          {
            source = "payload";
            name = "action";
          }
          {
            source = "payload";
            name = "number";
          }
          {
            source = "payload";
            name = "pull_request.draft";
          }
          {
            source = "payload";
            name = "pull_request.head.sha";
          }
          {
            source = "payload";
            name = "pull_request.base.sha";
          }
          {
            source = "payload";
            name = "pull_request.user.login";
          }
          {
            source = "payload";
            name = "pull_request.user.type";
          }
          {
            source = "payload";
            name = "repository.full_name";
          }
        ];
        trigger-rule = {
          and = [
            {
              match = {
                type = "value";
                value = "pull_request";
                parameter = {
                  source = "header";
                  name = "X-GitHub-Event";
                };
              };
            }
            {
              match = {
                type = "payload-hmac-sha256";
                secret = "";
                parameter = {
                  source = "header";
                  name = "X-Hub-Signature-256";
                };
              };
            }
          ];
        };
      }
    ]
  );

  writeHooks = pkgs.writeShellApplication {
    name = "pr-review-hooks";
    runtimeInputs = [ pkgs.jq ];
    text = ''
      umask 077
      jq '.[0]."trigger-rule".and[1].match.secret = $ENV.PR_REVIEW_WEBHOOK_SECRET' \
        ${hookTemplate} > "$RUNTIME_DIRECTORY/hooks.json"
    '';
  };
in
{
  options.services.pr-review = {
    enable = lib.mkEnableOption "GitHub pull-request reviewer";
    port = lib.mkOption {
      type = lib.types.port;
      default = 6552;
      description = "Loopback port the webhook listener binds.";
    };
    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/drive/state/pr-review";
      description = "Clone cache, worktrees, output and the reviewed-head markers.";
    };
    envFile = lib.mkOption {
      type = lib.types.str;
      default = config.age.secrets.pr-review-env.path;
      description = "Environment file with PR_REVIEW_GITHUB_TOKEN and PR_REVIEW_WEBHOOK_SECRET.";
    };
    model = lib.mkOption {
      type = lib.types.str;
      default = "llm-labile-cc/deepseek-v4.1-flash";
      description = "Model spec passed to maki.";
    };
    thinkingEffort = lib.mkOption {
      type = lib.types.str;
      default = "high";
      description = "Reasoning effort maki requests; empty uses maki's configured default.";
    };
    repositories = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "labi-le/maksut" ];
      description = "Only pull requests in these repositories are reviewed; each repository needs its own webhook pointing at this endpoint.";
    };
    timeoutSeconds = lib.mkOption {
      type = lib.types.int;
      default = 3600;
      description = "Wall-clock limit for one agent review.";
    };
    maxTurns = lib.mkOption {
      type = lib.types.int;
      default = 40;
      description = "Maximum number of maki agent turns for one review attempt.";
    };
    concurrency = lib.mkOption {
      type = lib.types.int;
      default = 5;
      description = "Reviews allowed at once; further dispatches wait for a free slot.";
    };
  };

  config = lib.mkIf cfg.enable {
    age.secrets.pr-review-env = {
      file = ../../secrets/pr-review-env.age;
      mode = "0400";
    };

    age.secrets.pr-review-llm-env = {
      file = ../../secrets/pr-review-llm-env.age;
      owner = user.name;
      group = config.users.users.${user.name}.group;
      mode = "0400";
    };

    systemd.services.pr-review-hook = {
      description = "GitHub pull-request review webhook";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      path = [
        runner
        pkgs.jq
      ];
      environment = commonEnv;
      serviceConfig = {
        User = user.name;
        Group = config.users.users.${user.name}.group;
        EnvironmentFile = cfg.envFile;
        RuntimeDirectory = "pr-review";
        RuntimeDirectoryMode = "0700";
        ExecStartPre = [
          "+${pkgs.coreutils}/bin/install -d -o ${user.name} -g ${
            config.users.users.${user.name}.group
          } ${cfg.stateDir}"
          "${writeHooks}/bin/pr-review-hooks"
        ];
        ExecStart = "${pkgs.webhook}/bin/webhook -hooks /run/pr-review/hooks.json -ip 127.0.0.1 -port ${toString cfg.port} -verbose";
        Restart = "on-failure";
        RestartSec = 5;
        NoNewPrivileges = true;
      };
      wantedBy = [ "multi-user.target" ];
      unitConfig.RequiresMountsFor = [ cfg.stateDir ];
    };

    systemd.services.pr-review-sweep = {
      description = "Dispatch reviews for pull requests the webhook missed";
      after = [
        "network-online.target"
        "pr-review-hook.service"
      ];
      wants = [ "network-online.target" ];
      path = [
        pkgs.curl
        pkgs.jq
      ];
      environment = commonEnv;
      serviceConfig = {
        Type = "oneshot";
        User = user.name;
        Group = config.users.users.${user.name}.group;
        EnvironmentFile = cfg.envFile;
        ExecStart = "${sweep}/bin/pr-review-sweep";
        TimeoutStartSec = "2min";
        NoNewPrivileges = true;
      };
      unitConfig.RequiresMountsFor = [ cfg.stateDir ];
    };

    systemd.timers.pr-review-sweep = {
      description = "Re-dispatch unreviewed pull requests";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "1min";
        AccuracySec = "10s";
        Unit = "pr-review-sweep.service";
      };
    };
  };
}

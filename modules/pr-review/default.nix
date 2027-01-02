{ config
, lib
, pkgs
, user
, ...
}:

let
  cfg = config.services.pr-review;

  commonEnv = {
    HOME = config.users.users.${user.name}.home;
    PR_REVIEW_STATE_DIR = cfg.stateDir;
    PR_REVIEW_LLM_ENV = config.age.secrets.pr-review-llm-env.path;
    PR_REVIEW_MODEL = cfg.model;
    PR_REVIEW_THINKING_EFFORT = cfg.thinkingEffort;
    PR_REVIEW_REPOS = lib.concatStringsSep " " cfg.repositories;
    PR_REVIEW_TIMEOUT = toString cfg.timeoutSeconds;
    PR_REVIEW_MAX_TURNS = toString cfg.maxTurns;
    PR_REVIEW_RESUME_MAX_TURNS = toString cfg.resumeMaxTurns;
    PR_REVIEW_MAX_ROUNDS = toString cfg.maxRounds;
    PR_REVIEW_SESSION_TTL_SECS = toString cfg.sessionTtlSeconds;
    PR_REVIEW_CONCURRENCY = toString cfg.concurrency;
    PR_REVIEW_BIND = cfg.bindHost;
    PR_REVIEW_PORT = toString cfg.port;
    PR_REVIEW_HARNESS = cfg.harness;
    PR_REVIEW_SANDBOX = cfg.sandboxMode;
    PR_REVIEW_BWRAP_BIN = "${pkgs.bubblewrap}/bin/bwrap";
    PR_REVIEW_BOT_AUTHORS =
      if cfg.botAuthors == [ ] then "," else lib.concatStringsSep "," cfg.botAuthors;
  }
  // lib.optionalAttrs (cfg.promptFile != null) {
    PR_REVIEW_PROMPT = toString cfg.promptFile;
  }
  // lib.optionalAttrs (cfg.harnessBin != null) {
    PR_REVIEW_HARNESS_BIN = cfg.harnessBin;
  }
  // lib.optionalAttrs (cfg.harnessConfigDir != null) {
    PR_REVIEW_HARNESS_CONFIG_DIR = cfg.harnessConfigDir;
  };
in
{
  options.services.pr-review = {
    enable = lib.mkEnableOption "GitHub pull-request reviewer";
    package = lib.mkPackageOption pkgs "andromalius" { };
    port = lib.mkOption {
      type = lib.types.port;
      default = 6552;
      description = "Loopback port the webhook listener binds.";
    };
    bindHost = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Address the webhook listener binds.";
    };
    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/drive/state/pr-review";
      description = "Mirror cache, sessions, backoff markers and metrics.";
    };
    envFile = lib.mkOption {
      type = lib.types.str;
      default = config.age.secrets.pr-review-env.path;
      description = "Environment file with PR_REVIEW_GITHUB_TOKEN and PR_REVIEW_WEBHOOK_SECRET.";
    };
    model = lib.mkOption {
      type = lib.types.str;
      default = "llm-labile-cc/deepseek-v4.1-flash";
      description = "Model spec passed to the harness.";
    };
    thinkingEffort = lib.mkOption {
      type = lib.types.str;
      default = "high";
      description = "Reasoning effort the harness requests.";
    };
    repositories = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "labi-le/maksut" ];
      description = "Only pull requests in these repositories are reviewed; each repository needs its own webhook pointing at this endpoint.";
    };
    timeoutSeconds = lib.mkOption {
      type = lib.types.int;
      default = 3600;
      description = "Wall-clock limit for one agent attempt.";
    };
    maxTurns = lib.mkOption {
      type = lib.types.int;
      default = 50;
      description = "Initial review turn budget.";
    };
    resumeMaxTurns = lib.mkOption {
      type = lib.types.int;
      default = 30;
      description = "Resume review turn budget.";
    };
    maxRounds = lib.mkOption {
      type = lib.types.int;
      default = 4;
      description = "Consecutive REQUEST_CHANGES rounds before the circuit breaker pauses automated reviews.";
    };
    sessionTtlSeconds = lib.mkOption {
      type = lib.types.int;
      default = 604800;
      description = "Per-PR session lifetime in seconds.";
    };
    concurrency = lib.mkOption {
      type = lib.types.int;
      default = 5;
      description = "Reviews allowed at once; further dispatches wait for a free slot.";
    };
    harness = lib.mkOption {
      type = lib.types.enum [
        "maki"
        "claude"
        "command"
      ];
      default = "maki";
      description = "Coding agent adapter.";
    };
    harnessBin = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Harness binary override.";
    };
    harnessConfigDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Harness configuration directory override.";
    };
    sandboxMode = lib.mkOption {
      type = lib.types.enum [
        "bwrap"
        "direct"
      ];
      default = "bwrap";
      description = "Sandbox mode for the harness.";
    };
    botAuthors = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "int8-ptr" ];
      description = "Logins that receive the batched bot directive.";
    };
    promptFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Optional system prompt override.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.harness == "maki" || cfg.harnessBin != null;
        message = "services.pr-review.harnessBin must be set when services.pr-review.harness is not maki.";
      }
    ];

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
        pkgs.bubblewrap
        pkgs.git
        pkgs.maki
        pkgs.ripgrep
      ];
      environment = commonEnv;
      serviceConfig = {
        User = user.name;
        Group = config.users.users.${user.name}.group;
        EnvironmentFile = cfg.envFile;
        RuntimeDirectory = "pr-review";
        RuntimeDirectoryMode = "0700";
        RuntimeDirectoryPreserve = "yes";
        ExecStartPre = [
          "+${pkgs.coreutils}/bin/install -d -o ${user.name} -g ${
            config.users.users.${user.name}.group
          } ${cfg.stateDir}"
        ];
        ExecStart = "${cfg.package}/bin/andromalius serve";
        KillMode = "mixed";
        TimeoutStopSec = "20s";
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
      environment = commonEnv;
      serviceConfig = {
        Type = "oneshot";
        User = user.name;
        Group = config.users.users.${user.name}.group;
        EnvironmentFile = cfg.envFile;
        RuntimeDirectory = "pr-review";
        RuntimeDirectoryMode = "0700";
        RuntimeDirectoryPreserve = "yes";
        ExecStart = "${cfg.package}/bin/andromalius sweep";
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

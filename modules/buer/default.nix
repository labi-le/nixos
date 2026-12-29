{
  config,
  lib,
  pkgs,
  ...
}:

let
  roboompTag = "v0.2.0";
  ompVersion = "19.8.15";
  miseVersion = "2026.12.13";
  botLogin = "int8-ptr";
  botId = "126324301";
  bindPort = 6543;
  dataDir = "/drive/state/buer";
  cargoSlotRelay = pkgs.callPackage ../../pkgs/cargo-slot-relay.nix { };
  repoAllowlistList = config.services.buer.repositories;
  repoAllowlist = lib.concatStringsSep "," repoAllowlistList;
  maintainerLogins = "labi-le";
  reviewerBots = "chatgpt-codex-connector,gemini-code-assist";
  reviewerBotLogin = lib.concatMapStringsSep "," (bot: "${bot}[bot]") (
    lib.splitString "," reviewerBots
  );
  model = "llm-labile/deepseek-v4.1-flash";
  maxConcurrency = 6;
  lightConcurrency = 2;
  maxSlots = maxConcurrency + lightConcurrency;
  toolchainNixpkgs = pkgs.fetchFromGitHub {
    owner = "NixOS";
    repo = "nixpkgs";
    rev = "9ae611a455b90cf061d8f332b977e387bda8e1ca";
    hash = "sha256-md8WlXOlfnIeHeOScMTTHFyf2d6iaTwPl2apR5EQ3P4=";
  };
  toolchainPkgs = import toolchainNixpkgs { system = pkgs.stdenv.hostPlatform.system; };
  toolchainShell = toolchainPkgs.mkShell {
    packages = with toolchainPkgs; [
      go
      gcc
      gopls
      gnumake
      golangci-lint
      goreleaser
      cargo
      rustc
      rustfmt
      clippy
      sccache
      pkg-config
      openssl
      sqlite
      python3
      ffmpeg
      yt-dlp
    ];
  };
  toolchainClosure = pkgs.closureInfo {
    rootPaths = [
      toolchainNixpkgs
      toolchainShell
      toolchainPkgs.nix
      toolchainPkgs.bash
      toolchainPkgs.coreutils
      toolchainPkgs.cacert
    ];
  };
  nixConfig = pkgs.writeText "buer-nix.conf" ''
    build-users-group = nixbld
    sandbox = false
    allowed-users = root ${lib.concatMapStringsSep " " (n: "omp-${toString n}") (lib.range 1 maxSlots)}
    trusted-users = root
    max-jobs = 1
    cores = 2
    experimental-features = nix-command flakes
    accept-flake-config = false
    substituters = https://cache.nixos.org
    trusted-public-keys = cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=
  '';
  daemonPasswd = pkgs.writeText "buer-nix-passwd" (
    "root:x:0:0::/root:/bin/sh\n"
    + lib.concatMapStrings (
      n: "omp-${toString n}:x:${toString (2000 + n)}:${toString (2000 + n)}::/var/empty:/bin/false\n"
    ) (lib.range 1 maxSlots)
    + lib.concatMapStrings (
      n: "nixbld${toString n}:x:${toString (30000 + n)}:30000::/var/empty:/bin/false\n"
    ) (lib.range 1 maxConcurrency)
  );
  daemonGroup = pkgs.writeText "buer-nix-group" (
    "root:x:0:\n"
    + "omp:x:2000:\n"
    + "omp-cache:x:1999:\n"
    + "nixbld:x:30000:${
      lib.concatMapStringsSep "," (n: "nixbld${toString n}") (lib.range 1 maxConcurrency)
    }\n"
    + lib.concatMapStrings (n: "omp-${toString n}:x:${toString (2000 + n)}:\n") (lib.range 1 maxSlots)
  );
  cargoSlotWrapper = pkgs.writeText "buer-cargo-slot" ''
    #!/bin/sh
    if [ "''${ROBOMP_LIGHT_SLOT:-}" = "1" ]; then
      echo "native builds are blocked in this slot: call the request_build_slot tool, and this session continues in one that can build" >&2
      exit 1
    fi
    exec /usr/local/bin/cargo-slot-real "$@"
  '';
  nixShellWrapper = pkgs.writeText "buer-nix-shell" ''
    #!/bin/bash
    set -euo pipefail
    if [ "$(id -u)" -ne 0 ]; then
      : "''${XDG_DATA_HOME:?robomp workspace environment is required}"
      : "''${XDG_CACHE_HOME:?robomp workspace environment is required}"
      export GOPATH="$XDG_DATA_HOME/go"
      export GOCACHE="$XDG_CACHE_HOME/go-build"
    fi
    exec ${toolchainPkgs.nix}/bin/nix-shell "$@"
  '';
  toolchainDockerfile = pkgs.writeText "Dockerfile.buer-toolchain" ''
    ARG ROBOMP_BASE
    FROM ''${ROBOMP_BASE} AS worker
    COPY store/ /nix/store/
    COPY registration /tmp/nix-registration
    COPY nix.conf /etc/nix/nix.conf
    COPY nix-shell /usr/local/bin/nix-shell
    COPY cargo-slot /usr/local/bin/cargo-slot-real
    COPY cargo-slot-wrapper /usr/local/bin/cargo-slot
    COPY fonts/ /usr/share/fonts/truetype/dejavu/
    COPY daemon-root/ /buer-daemon-root/
    ENV PATH=/usr/local/bin:${toolchainPkgs.nix}/bin:$PATH \
        NIX_PATH=nixpkgs=${toolchainNixpkgs} \
        NIX_REMOTE=daemon \
        NIX_SSL_CERT_FILE=${toolchainPkgs.cacert}/etc/ssl/certs/ca-bundle.crt
    RUN mkdir -p /nix/var/nix/daemon-socket /nix/var/nix/gcroots /nix/var/nix/profiles \
        && NIX_REMOTE=local nix-store --load-db < /tmp/nix-registration \
        && rm /tmp/nix-registration \
        && chown 0:30000 /nix/store \
        && chmod 1775 /nix/store \
        && chmod 0755 /nix/var/nix/daemon-socket
    RUN chmod 0755 /usr/local/bin/nix-shell \
        && chmod 1777 /buer-daemon-root/tmp
    FROM scratch AS daemon
    COPY --from=worker /nix /nix
    COPY nix.conf /etc/nix/nix.conf
    COPY passwd /etc/passwd
    COPY group /etc/group
    COPY --from=worker /buer-daemon-root/ /
    ENV PATH=${toolchainPkgs.nix}/bin:${toolchainPkgs.coreutils}/bin:${toolchainPkgs.bash}/bin \
        NIX_SSL_CERT_FILE=${toolchainPkgs.cacert}/etc/ssl/certs/ca-bundle.crt \
        HOME=/root \
        TMPDIR=/tmp
    ENTRYPOINT ["${toolchainPkgs.nix}/bin/nix-daemon"]
  '';
  toolchainContext = pkgs.runCommand "buer-toolchain-context" { } ''
    mkdir -p $out/store $out/fonts $out/daemon-root/bin $out/daemon-root/tmp $out/daemon-root/root $out/daemon-root/var/empty
    chmod 1777 $out/daemon-root/tmp
    while IFS= read -r storePath; do
      cp -a --no-preserve=ownership "$storePath" $out/store/
    done < ${toolchainClosure}/store-paths
    cp ${toolchainClosure}/registration $out/registration
    cp ${nixConfig} $out/nix.conf
    cp ${daemonPasswd} $out/passwd
    cp ${daemonGroup} $out/group
    cp ${nixShellWrapper} $out/nix-shell
    install -m 0755 ${cargoSlotRelay.client}/bin/cargo-slot $out/cargo-slot
    install -m 0755 ${cargoSlotWrapper} $out/cargo-slot-wrapper
    cp ${pkgs.dejavu_fonts.minimal}/share/fonts/truetype/DejaVuSans.ttf $out/fonts/
    cp ${toolchainDockerfile} $out/Dockerfile
    ln -s ${toolchainPkgs.bash}/bin/bash $out/daemon-root/bin/sh
    ln -s ${toolchainPkgs.coreutils}/bin/false $out/daemon-root/bin/false
  '';
  toolchainRevision = builtins.substring 0 12 (
    builtins.hashString "sha256" "${toolchainContext}|${robompSource}"
  );

  src = pkgs.fetchFromGitHub {
    owner = "stencil-hq";
    repo = "roboomp";
    tag = roboompTag;
    hash = "sha256-Iv6fwT87+7d1cVcXWYkPFMLOs3v0TSoyKAQQrzq5HcY=";
  };

  upstreamBotImage = "roboomp:${roboompTag}-src-${
    builtins.substring 0 12 (builtins.hashString "sha256" (toString robompSource))
  }";
  botImage = "roboomp:${roboompTag}-nix-${toolchainRevision}";
  daemonImage = "roboomp-nix:${roboompTag}-${toolchainRevision}";

  robompSource = pkgs.runCommand "robomp-src-${roboompTag}-500k-local-logs" { } ''
    cp -r --no-preserve=mode,ownership ${src}/. $out/
    ${pkgs.gnused}/bin/sed -i 's/time\.strftime("%H:%M:%S", time\.gmtime(record\.created))/time.strftime("%H:%M:%S", time.localtime(record.created))/' $out/src/robomp/logging_config.py
    ${pkgs.gnugrep}/bin/grep -q 'time.strftime("%H:%M:%S", time.localtime(record.created))' $out/src/robomp/logging_config.py
    ${pkgs.gnugrep}/bin/grep -q 'time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(record.created))' $out/src/robomp/logging_config.py
    ${pkgs.patch}/bin/patch -d $out -p1 < ${./robomp-idle-compaction.patch}
    ${pkgs.gnugrep}/bin/grep -q 'idle_compact_threshold_tokens' $out/src/robomp/config.py
    ${pkgs.gnugrep}/bin/grep -q '_compact_idle_session' $out/src/robomp/worker.py
    ${pkgs.patch}/bin/patch -d $out -p1 < ${./robomp-commit-gate.patch}
    ${pkgs.gnugrep}/bin/grep -q '_check_commit_messages' $out/src/robomp/host_tools.py
    ${pkgs.gnugrep}/bin/grep -q 'COMPONENT: imperative description' $out/src/robomp/prompts/system_append.md
    ${pkgs.gnugrep}/bin/grep -q 'ROBOMP_LIGHT_SLOT' $out/src/robomp/worker.py
    ${pkgs.patch}/bin/patch -d $out -p1 < ${./robomp-agent-home.patch}
    ${pkgs.gnugrep}/bin/grep -q 'src.is_dir() and not any(src.iterdir())' $out/src/robomp/worker.py
    ${pkgs.patch}/bin/patch -d $out -p1 < ${./robomp-webhook-token.patch}
    ${pkgs.gnugrep}/bin/grep -q 'request.app.state.hooks or request.app.state.github' $out/src/robomp/proxy/server.py
    ${pkgs.gnugrep}/bin/grep -q 'webhook_admin' $out/src/robomp/console.py
  '';

  skills = import ../skills-pins.nix { inherit lib pkgs; };

  ompWrapper = pkgs.writeText "buer-omp" ''
    #!/bin/sh
    skip_gates=0
    for arg in "$@"; do
      case "$arg" in
        --no-tools|--no-tools=*|--help|-h|--version) skip_gates=1 ;;
      esac
    done
    if [ "$skip_gates" -eq 0 ]; then
      for name in comment-gate.ts commit-gate.ts file-edit-gate.ts git-upstream-gate.ts; do
        file="/srv/agent-home/.omp/agent/extensions/$name"
        if [ -f "$file" ]; then
          set -- "$@" -e "$file"
        fi
      done
    fi
    exec /usr/local/bin/omp "$@"
  '';

  robompConfig = (pkgs.formats.toml { }).generate "robomp.toml" {
    name = "buer";
    bot = {
      login = botLogin;
      git_author_name = botLogin;
      git_author_email = "${botId}+${botLogin}@users.noreply.github.com";
      maintainers = lib.splitString "," maintainerLogins;
      reviewer_bots = lib.splitString "," reviewerBots;
      brand_name = "buer";
    };
    github = {
      mode = "proxy";
      proxy_url = "http://buer-gh-proxy:8081";
      repo_allowlist = repoAllowlistList;
    };
    agent = {
      inherit model;
      thinking = "off";
      max_event_history = 500000;
      omp_command = "/config/buer-omp";
    };
    runtime = {
      task_timeout_seconds = 2400;
      task_timeout_hard_grace_seconds = 60;
      request_timeout_seconds = 120;
      shutdown_drain_timeout_seconds = 25;
      shutdown_kill_timeout_seconds = 5;
      reclaim_workspace_caches = true;
    };
    rate_limit = {
      window_seconds = 3600;
      default = 10;
      contributor = 10;
      unlimited = lib.splitString "," reviewerBotLogin;
    };
    question_autoclose = {
      enabled = true;
      hours = 4;
      scan_seconds = 60;
    };
    issue_index = {
      sync_seconds = 900;
    };
    gateway = {
      type = "openai-compat";
      url = "http://litellm:4000/v1";
      token_env = "ROBOMP_LITELLM_KEY";
      provider = "llm-labile";
      discovery = "litellm";
    };
  };
  ompConfig = (pkgs.formats.yaml { }).generate "buer-omp-config.yml" (
    (import ../omp/settings/compaction.nix)
    // {
      eval.js = false;
      defaultThinkingLevel = "auto";
      providers.autoThinkingMaxEffort = "high";
    }
  );
  buerConfig = pkgs.runCommand "buer-config" { } ''
    mkdir -p $out/agent/.agent/rules $out/agent/.omp/agent/rules $out/agent/.omp/agent/extensions $out/agent/.omp/agent/skills/humanizer
    cp ${robompConfig} $out/robomp.toml
    install -m 0755 ${ompWrapper} $out/buer-omp
    cp ${./agent-AGENTS.md} $out/agent/.agent/AGENTS.md
    cp ${./commit-style.md} $out/agent/.agent/rules/commit-style.md
    cp ${../omp/rules/code-comments.md} $out/agent/.agent/rules/code-comments.md
    cp ${../omp/rules/project-naming.md} $out/agent/.agent/rules/project-naming.md
    cp ${../omp/rules/commit-style.md} $out/agent/.omp/agent/rules/commit-style.md
    cp ${../omp/rules/code-comments.md} $out/agent/.omp/agent/rules/code-comments.md
    cp ${../omp/rules/project-naming.md} $out/agent/.omp/agent/rules/project-naming.md
    cp ${../omp/extensions/commit-gate.ts} $out/agent/.omp/agent/extensions/commit-gate.ts
    cp ${../omp/extensions/comment-gate.ts} $out/agent/.omp/agent/extensions/comment-gate.ts
    cp ${../omp/extensions/file-edit-gate.ts} $out/agent/.omp/agent/extensions/file-edit-gate.ts
    cp ${../omp/extensions/git-upstream-gate.ts} $out/agent/.omp/agent/extensions/git-upstream-gate.ts
    cp ${ompConfig} $out/agent/.omp/agent/config.yml
    cp ${skills.humanizerSkill}/SKILL.md $out/agent/.omp/agent/skills/humanizer/SKILL.md
  '';

  composeEnv = pkgs.writeText "buer.env" ''
    BUER_IMAGE=${botImage}
    BUER_PROXY_IMAGE=${upstreamBotImage}
    BUER_NIX_IMAGE=${daemonImage}
    BUER_NIX_VOLUME=buer-nix-${toolchainRevision}
    BUER_DATA=${dataDir}
    BUER_CONFIG=${buerConfig}
    BUER_BIND_PORT=${toString bindPort}
    ROBOMP_MAX_CONCURRENCY=${toString maxConcurrency}
    ROBOMP_LIGHT_CONCURRENCY=${toString lightConcurrency}
    ROBOMP_IDLE_COMPACT_THRESHOLD_TOKENS=100000
    ROBOMP_IDLE_COMPACT_TIMEOUT_SECONDS=180
    ROBOMP_PUBLIC_URL=https://buer.labile.cc
    ROBOMP_REPO_ALLOWLIST=${repoAllowlist}
  '';

  compose = "${pkgs.docker-compose}/bin/docker-compose --file ${./docker-compose.yml}";
in
{
  imports = [ ./options.nix ];

  age.secrets.buer-env = {
    file = ../../secrets/buer-env.age;
    mode = "0400";
  };

  systemd.services.buer-images = {
    description = "Build the buer container images (upstream roboomp ${roboompTag}, omp ${ompVersion})";
    after = [
      "docker.service"
      "network-online.target"
    ];
    wants = [ "network-online.target" ];
    requires = [ "docker.service" ];
    wantedBy = [ "multi-user.target" ];
    path = [
      pkgs.docker
      pkgs.coreutils
    ];
    unitConfig.RequiresMountsFor = [ "/drive/state" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = "infinity";
    };
    script = ''
      set -euo pipefail
      install -d -m 0755 ${dataDir}
      marker=${dataDir}/image-rev
      want='${robompSource}|${upstreamBotImage}|${toolchainContext}|${botImage}|${daemonImage}|${ompVersion}'
      if [ -r "$marker" ] && [ "$(cat "$marker")" = "$want" ]; then
        exit 0
      fi
      docker build --tag ${upstreamBotImage} --target base \
        --build-arg OMP_VERSION=${ompVersion} \
        --build-arg MISE_VERSION=${miseVersion} \
        --build-arg 'OMP_RPC_SPEC=omp-rpc @ git+https://github.com/can1357/oh-my-pi@v${ompVersion}#subdirectory=sdk/python/omp-rpc' \
        ${robompSource}
      docker build --target worker --tag ${botImage} --build-arg ROBOMP_BASE=${upstreamBotImage} ${toolchainContext}
      docker build --target daemon --tag ${daemonImage} --build-arg ROBOMP_BASE=${upstreamBotImage} ${toolchainContext}
      printf '%s' "$want" > "$marker"
    '';
  };

  systemd.services.buer-replay-token = {
    description = "Per-boot dashboard token for buer (trigger, cancel, replay)";
    wantedBy = [ "multi-user.target" ];
    before = [ "buer.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      RuntimeDirectory = "buer";
      ExecStart = "${pkgs.writeShellScript "buer-replay-token" ''
        umask 077
        printf 'ROBOMP_REPLAY_TOKEN=%s\n' "$(${pkgs.openssl}/bin/openssl rand -hex 32)" > /run/buer/replay-token.env
      ''}";
    };
  };

  systemd.services.cargo-slot-relay = {
    description = "cargo-slot relay — run container build requests on pc";
    after = [
      "network-online.target"
      "cargo-slot-staging.service"
    ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      RuntimeDirectory = "cargo-slot";
      RuntimeDirectoryMode = "0755";
      Restart = "always";
      RestartSec = "5s";
      Environment = [
        "PATH=/run/current-system/sw/bin:/usr/bin:/bin"
        "CARGO_SLOT_ALLOWED_UIDS=2001-${toString (2000 + maxConcurrency)}"
        "CARGO_SLOT_SETPRIV=${pkgs.util-linux}/bin/setpriv"
      ];
      ExecStart = "${cargoSlotRelay.server}";
      NoNewPrivileges = true;
      PrivateTmp = true;
    };
  };

  systemd.services.cargo-slot-staging = {
    description = "Prepare the labile-owned staging tree for cargo-slot relay";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StateDirectory = "cargo-slot";
      ExecStart = "${pkgs.writeShellScript "cargo-slot-staging" ''
        install -d -o labile -g users -m 0755 /var/lib/cargo-slot/staging /var/lib/cargo-slot/home
      ''}";
    };
  };

  systemd.services.buer = {
    description = "buer — GitHub triage and pull-request bot (upstream roboomp ${roboompTag})";
    after = [
      "docker.service"
      "docker-litellm.service"
      "docker-network-litellm.service"
      "buer-images.service"
      "network-online.target"
      "buer-replay-token.service"
      "cargo-slot-relay.service"
    ];
    wants = [
      "network-online.target"
      "cargo-slot-relay.service"
    ];
    requires = [
      "docker.service"
      "docker-network-litellm.service"
      "buer-images.service"
      "buer-replay-token.service"
    ];
    wantedBy = [ "multi-user.target" ];
    unitConfig.RequiresMountsFor = [ "/drive/state" ];
    preStart = ''
      if [ ! -e ${dataDir}/.roboomp-0.2.0-migrated ]; then
        rm -rf ${dataDir}/workspaces/_pool ${dataDir}/cache
        touch ${dataDir}/.roboomp-0.2.0-migrated
      fi
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = "infinity";
      TimeoutStopSec = 60;
      WorkingDirectory = dataDir;
      EnvironmentFile = [
        composeEnv
        config.age.secrets.buer-env.path
        "/run/buer/replay-token.env"
      ];
      ExecStart = "${compose} up --detach --remove-orphans";
      ExecStop = "${compose} down";
      ExecStartPost = "-${pkgs.python3}/bin/python3 ${./labels_sync.py} --base-url http://127.0.0.1:${toString bindPort} --repos ${repoAllowlist}";
    };
    restartTriggers = [
      (builtins.hashFile "sha256" ../../secrets/buer-env.age)
      (builtins.hashFile "sha256" composeEnv)
    ];
  };

  systemd.services.buer-watchdog = {
    description = "buer delivery watchdog — replay GitHub hook deliveries the webhook never received";
    after = [ "buer.service" ];
    requires = [ "buer.service" ];
    unitConfig.RequiresMountsFor = [ "/drive/state" ];
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "buer-watch";
      StateDirectoryMode = "0700";
      EnvironmentFile = config.age.secrets.buer-env.path;
      Environment = [
        "WATCH_REPOS=${repoAllowlist}"
        "WATCH_ENDPOINT=http://127.0.0.1:${toString bindPort}/webhook/github"
        "WATCH_DB=${dataDir}/robomp.sqlite"
        "WATCH_STATE_DIR=/var/lib/buer-watch"
      ];
      ExecStart = "${pkgs.python3}/bin/python3 ${./watchdog.py} --lookback 3900 --retry-after 900";
    };
  };

  systemd.timers.buer-watchdog = {
    description = "Poll GitHub hook deliveries for transport losses every three minutes";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "3min";
      OnUnitActiveSec = "3min";
      AccuracySec = "30s";
      Persistent = false;
    };
  };

  systemd.services.buer-labels = {
    description = "buer taxonomy label sync for watched repositories";
    after = [ "buer.service" ];
    requires = [ "buer.service" ];
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "240s";
      EnvironmentFile = "/run/buer/replay-token.env";
      ExecStart = "${pkgs.python3}/bin/python3 ${./labels_sync.py} --base-url http://127.0.0.1:${toString bindPort} --repos ${repoAllowlist}";
    };
  };

  systemd.timers.buer-labels = {
    description = "Check watched repositories for missing taxonomy labels every 15 minutes";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnActiveSec = "15min";
      OnUnitActiveSec = "15min";
      AccuracySec = "1min";
      Persistent = false;
    };
  };
}

{
  config,
  lib,
  pkgs,
  telegramSecret,
}:

let
  chromaPort = 8931;
  telegramPort = 8932;
  telegramRemoteUrl = "http://${config.network.serverAddress}:${toString telegramPort}/mcp";
  telegramLazyScript = ../telegram_lazy.py;

  chromaCommand = pkgs.writeShellScript "omp-chroma-mcp" ''
    exec ${pkgs.uv}/bin/uvx --python-preference only-managed --python 3.14 --from 'chroma-mcp==0.2.6' \
      --with 'pydantic<2.14' \
      --with 'chromadb==${config.services.chromadb.package.version}' \
      python -c '
    import functools
    import sys
    import chroma_mcp.server as server

    server.print = functools.partial(print, file=sys.stderr)
    server.main()
    ' \
      --client-type http \
      --host ${config.services.index-repo.host} \
      --port ${toString config.services.index-repo.port} \
      --ssl ${lib.boolToString config.services.index-repo.ssl}
  '';

  chromaProxyCommand = pkgs.writeShellScript "omp-chroma-mcp-proxy" ''
    exec ${pkgs.mcp-proxy}/bin/mcp-proxy \
      --host 127.0.0.1 \
      --port ${toString chromaPort} \
      --transport streamablehttp \
      -- ${chromaCommand}
  '';

  telegramCommand = pkgs.writeShellScript "omp-telegram-mcp" ''
    set -euo pipefail
    set -a
    source /run/agenix/telegram-mcp
    set +a
    export TELEGRAM_SESSION_LOCK=shared
    export MCP_TRANSPORT=http
    export MCP_HOST=0.0.0.0
    export MCP_PORT=${toString telegramPort}
    export MCP_ALLOWED_HOSTS="127.0.0.1:${toString telegramPort},localhost:${toString telegramPort},${config.network.serverAddress}:${toString telegramPort}"
    export TELEGRAM_ALLOWED_ROOTS="$HOME/nix,/tmp"
    export TELEGRAM_SERVER_ROOTS_ONLY=1
    exec ${pkgs.uv}/bin/uvx --from \
      'git+https://github.com/chigwell/telegram-mcp.git@f868cb3b1075aa84e5b6adc214a8870306147794' \
      python ${telegramLazyScript}
  '';

  mcpJson = pkgs.writeText "mcp.json" (
    builtins.toJSON {
      "$schema" =
        "https://raw.githubusercontent.com/can1357/oh-my-pi/main/packages/coding-agent/src/config/mcp-schema.json";
      mcpServers = {
        chroma = {
          type = "http";
          url = "http://127.0.0.1:${toString chromaPort}/mcp";
        };
        context7 = {
          type = "http";
          url = "https://mcp.context7.com/mcp";
        };
        telegram = {
          type = "http";
          url =
            if telegramSecret != null then
              "http://127.0.0.1:${toString telegramPort}/mcp"
            else
              telegramRemoteUrl;
        };
      };
    }
  );

  services = {
    omp-mcp-chroma = {
      description = "OMP Chroma MCP server";
      wantedBy = [ "default.target" ];
      after = [ "network-online.target" ];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        ExecStart = "${chromaProxyCommand}";
        Restart = "always";
        RestartSec = 3;
      };
    };
  }
  // lib.optionalAttrs (telegramSecret != null) {
    omp-mcp-telegram = {
      description = "OMP Telegram MCP server";
      wantedBy = [ "default.target" ];
      after = [ "network-online.target" ];
      path = [ pkgs.git pkgs.openssh ];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        ExecStart = "${telegramCommand}";
        Restart = "always";
        RestartSec = 5;
      };
      restartTriggers = [
        (builtins.hashFile "sha256" config.age.secrets.telegram-mcp.file)
      ];
    };
  };
in
{
  inherit
    mcpJson
    telegramCommand
    telegramPort
    services
    ;
}

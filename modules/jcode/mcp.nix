{ config, lib, pkgs }:

let
  telegramPort = 8932;
  telegramSecret = config.age.secrets.telegram-mcp or null;
  telegramRemoteUrl = "http://${config.network.serverAddress}:${toString telegramPort}/mcp";
  telegram =
    if telegramSecret != null then
      {
        type = "http";
        url = "http://127.0.0.1:${toString telegramPort}/mcp";
        timeout_secs = 300;
      }
    else
      {
        type = "stdio";
        command = "${pkgs.mcp-proxy}/bin/mcp-proxy";
        args = [
          "--transport"
          "streamablehttp"
          telegramRemoteUrl
        ];
        timeout_secs = 300;
      };

  chromaScript = ''
    import functools
    import sys
    import chroma_mcp.server as server

    server.print = functools.partial(print, file=sys.stderr)
    server.main()
  '';
in
pkgs.writeText "jcode-mcp.json" (
  builtins.toJSON {
    mcpServers = {
      chroma = {
        type = "stdio";
        command = "${pkgs.uv}/bin/uvx";
        args = [
          "--python-preference"
          "only-managed"
          "--python"
          "3.14"
          "--from"
          "chroma-mcp==0.2.6"
          "--with"
          "pydantic<2.14"
          "--with"
          "chromadb==${config.services.chromadb.package.version}"
          "python"
          "-c"
          chromaScript
          "--client-type"
          "http"
          "--host"
          config.services.index-repo.host
          "--port"
          (toString config.services.index-repo.port)
          "--ssl"
          (lib.boolToString config.services.index-repo.ssl)
        ];
        timeout_secs = 120;
      };
      context7 = {
        type = "http";
        url = "https://mcp.context7.com/mcp";
        timeout_secs = 60;
      };
      inherit telegram;
    };
  }
)

{
  config,
  lib,
  pkgs,
}:

let
  toml = pkgs.formats.toml { };
  telegramPort = 8932;
  telegramSecret = config.age.secrets.telegram-mcp or null;
  telegramUrl =
    if telegramSecret != null then
      "http://127.0.0.1:${toString telegramPort}/mcp"
    else
      "http://${config.network.serverAddress}:${toString telegramPort}/mcp";

  chromaScript = ''
    import functools
    import sys
    import chroma_mcp.server as server

    server.print = functools.partial(print, file=sys.stderr)
    server.main()
  '';

  servers = {
    chroma = {
      command = [
        "${pkgs.uv}/bin/uvx"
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
    };
    context7 = {
      url = "https://mcp.context7.com/mcp";
    };
    telegram = {
      url = telegramUrl;
    };
  };
in
toml.generate "mcp.toml" { mcp = servers; }

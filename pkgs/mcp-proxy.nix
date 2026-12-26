{ fetchFromGitHub, python3Packages }:

let
  pythonPackages = python3Packages.overrideScope (
    _final: prev: {
      mcp = prev.mcp_1.overrideAttrs (_: {
        version = "1.30.0";
        src = fetchFromGitHub {
          owner = "modelcontextprotocol";
          repo = "python-sdk";
          tag = "v1.30.0";
          hash = "sha256-EkmTqsK+vBJcURuwFkhtNJMFgtzgw/7Cd+Fpav4P/ko=";
        };
        doCheck = false;
      });
    }
  );
in
pythonPackages.buildPythonApplication {
  pname = "mcp-proxy";
  version = "0.15.4";
  pyproject = true;
  src = fetchFromGitHub {
    owner = "sparfenyuk";
    repo = "mcp-proxy";
    tag = "v0.15.4";
    hash = "sha256-5wpQdUrExo/Q0SQjFQX1nf3F8dZK1/XMu2bM2OH3P/U=";
  };
  build-system = [ pythonPackages.setuptools ];
  dependencies = with pythonPackages; [
    anyio
    certifi
    cryptography
    httpx-auth
    mcp
    pydantic-settings
    pyjwt
    python-multipart
    starlette
    uvicorn
  ];
  pythonImportsCheck = [ "mcp_proxy" ];
}

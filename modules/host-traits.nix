{ lib, ... }:
{
  options.mySystem.traits = {
    llmSecrets = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Declare and decrypt the LLM provider secrets and Nix access tokens on this host.";
    };
    cachePush = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Push locally built store paths to the binary cache.";
    };
    telegramMcp = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Declare the Telegram MCP secret and expose the server MCP endpoint on this host.";
    };
    keychronStatus = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable the Keychron Litellm status integration in the Niri session.";
    };
    workMount = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Declare the work MCP secrets mounted under /run/agenix/work.";
    };
  };
}

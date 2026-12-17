{ config, lib }:

let
  poolCatalog = import ../litellm/models { inherit lib; };

  poolModel = group: {
    id = group.name;
    reasoning = (group.reasoningEffortLevels or [ ]) != [ ];
    context_window = group.maxInputTokens;
    input = [ "text" ] ++ lib.optional (group.supportsVision or false) "image";
  };

  poolModels = map poolModel (
    builtins.filter (
      group: !(builtins.elem (group.mode or null) [ "audio_transcription" "audio_speech" ])
    ) poolCatalog.groups
  );

  freeModels = [
    {
      id = "beam-contributor";
      reasoning = true;
      context_window = 1048576;
    }
    {
      id = "iceman-contributor-free";
      reasoning = true;
      context_window = 262144;
    }
    {
      id = "subq-savant-1.4-free";
      reasoning = true;
      context_window = 4194304;
      input = [
        "text"
        "image"
      ];
    }
  ];

  hasLlmLabileSecret = (config.age.secrets.llm-labile-env or null) != null;

  llmLabileProvider = {
    type = "openai-compatible";
    base_url = "https://llm.labile.cc/v1";
    api_key_env = "LLM_LABILE_API_KEY";
    env_file = "llm-labile.env";
    default_model = "deepseek-v4.1-flash";
    model_catalog = true;
    supports_reasoning_effort = true;
    models = poolModels ++ freeModels;
  };

  baseProviders = {
    byesu = {
      type = "openai-compatible";
      base_url = "https://ru.byesu.com/v1";
      api_key_env = "BYESU_API_KEY";
      env_file = "byesu.env";
      default_model = "claude-haiku-5-5";
      model_catalog = true;
      models = [
        {
          id = "claude-opus-5-5";
          reasoning = true;
          context_window = 1000000;
        }
        {
          id = "claude-sonnet-5-5";
          reasoning = true;
          context_window = 1000000;
        }
        {
          id = "claude-haiku-5-5";
          reasoning = true;
          context_window = 1000000;
        }
        {
          id = "gemini-3.8-flash";
          reasoning = true;
          context_window = 1048576;
        }
        {
          id = "gemini-3.8-flash-high";
          reasoning = true;
          context_window = 1048576;
        }
        {
          id = "gemini-3.1-pro-low";
          reasoning = true;
          context_window = 1048576;
        }
        {
          id = "kimi-k3";
          reasoning = true;
          context_window = 1048576;
        }
      ];
    };
    closerouter = {
      type = "openai-compatible";
      base_url = "https://api.closerouter.dev/v1";
      api_key_env = "LITELLM_CLOSEROUTER";
      env_file = "closerouter.env";
      default_model = "deepseek/deepseek-v4.1-flash";
      model_catalog = true;
      models = [
        {
          id = "deepseek/deepseek-v4-pro-0813";
          reasoning = true;
          context_window = 1000000;
        }
        {
          id = "deepseek/deepseek-v4.1-flash";
          reasoning = true;
          context_window = 1000000;
        }
        {
          id = "qwen/qwen3.8-flash";
          reasoning = true;
          context_window = 1000000;
        }
        {
          id = "qwen/qwen3.8-max";
          reasoning = true;
          context_window = 1000000;
        }
      ];
    };
    plusvibe = {
      type = "openai-compatible";
      base_url = "https://plusvibeapi.ru/v1";
      api_key_env = "PLUSVIBE_API_KEY";
      env_file = "plusvibe.env";
      default_model = "claude-haiku-5.5";
      model_catalog = true;
      models = [
        {
          id = "claude-opus-5.5";
          reasoning = true;
          context_window = 1000000;
        }
        {
          id = "claude-sonnet-5.5";
          reasoning = true;
          context_window = 1000000;
        }
        {
          id = "claude-haiku-5.5";
          reasoning = true;
          context_window = 1000000;
        }
        {
          id = "gpt-6.2-sol";
          reasoning = true;
          context_window = 1050000;
        }
        {
          id = "google/gemini-4-argon";
          reasoning = true;
          context_window = 1000000;
        }
        {
          id = "google/gemini-3.8-flash";
          reasoning = true;
          context_window = 1000000;
        }
        {
          id = "deepseek-v4.1-flash";
          reasoning = true;
          context_window = 900000;
        }
        {
          id = "moonshotai/kimi-k3";
          reasoning = true;
          context_window = 1048576;
        }
        {
          id = "z-ai/glm-5.4";
          reasoning = true;
          context_window = 1048000;
        }
      ];
    };
    refuseless = {
      type = "openai-compatible";
      base_url = "https://api.refuseless.com/v1";
      api_key_env = "REFUSELESS_API_KEY";
      env_file = "refuseless.env";
      default_model = "deepseek-v4.1-flash-fast";
      model_catalog = true;
      models = [
        {
          id = "glm-5.3-flash-abliterated";
          reasoning = true;
          context_window = 1048576;
        }
        {
          id = "glm-5.3-abliterated";
          reasoning = true;
          context_window = 1048576;
        }
        {
          id = "deepseek-v4.1-flash-abliterated-fast";
          reasoning = true;
          context_window = 1048576;
        }
        {
          id = "deepseek-v4.1-flash-abliterated";
          reasoning = true;
          context_window = 1048576;
        }
        {
          id = "deepseek-v4.1-flash-fast";
          reasoning = true;
          context_window = 1048576;
        }
        {
          id = "minimax-m3.1-flash";
          reasoning = true;
          context_window = 1048576;
        }
        {
          id = "kimi-k3.1-pro-abliterated";
          reasoning = true;
          context_window = 1048576;
        }
        {
          id = "kimi-k3.1-pro";
          reasoning = true;
          context_window = 1048576;
        }
        {
          id = "qwen4-35b-abliterated";
          reasoning = true;
          context_window = 1048576;
        }
      ];
    };
    inkling = {
      type = "openai-compatible";
      base_url = "http://pc:8195/v1";
      auth = "none";
      requires_api_key = false;
      default_model = "inkling2-mini-ie";
      models = [
        {
          id = "inkling2-mini-ie";
          reasoning = true;
          context_window = 262144;
          input = [
            "text"
            "image"
          ];
        }
      ];
    };
  }
  // lib.optionalAttrs hasLlmLabileSecret {
    llm-labile-deepseek = llmLabileProvider;
    llm-labile =
      (lib.removeAttrs llmLabileProvider [
        "default_model"
        "models"
      ])
      // {
        model_catalog = false;
        models = [ ];
      };
  };

  extensionProviders = config.jcode.extensions.providers;

  defaultRoute =
    if hasLlmLabileSecret then
      {
        provider = "llm-labile-deepseek";
        model = "deepseek-v4.1-flash";
      }
    else
      {
        provider = "opencode-go";
        model = "deepseek-v4.1-flash";
      };

  providerNameCollisions = lib.attrNames (builtins.intersectAttrs baseProviders extensionProviders);
in
{
  inherit
    baseProviders
    extensionProviders
    defaultRoute
    providerNameCollisions
    ;
}

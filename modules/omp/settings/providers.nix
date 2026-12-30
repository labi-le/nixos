{
  config,
  lib,
  pkgs,
}:

let
  litellmSecret = config.age.secrets.litellm-env or null;
  litellmKey =
    envName:
    if litellmSecret != null then
      "!${pkgs.gnused}/bin/sed -n 's/^${envName}=//p' ${litellmSecret.path}"
    else
      envName;
  closerouterApiKey = litellmKey "LITELLM_CLOSEROUTER";

  llmLabileSecret = config.age.secrets.llm-labile-env or null;
  llmLabileKey =
    if llmLabileSecret != null then
      "!${pkgs.gnused}/bin/sed -n 's/^LLM_LABILE_API_KEY=//p' ${llmLabileSecret.path}"
    else
      "LLM_LABILE_API_KEY";

  byesuSecret = config.age.secrets.byesu-env or null;
  byesuKey =
    if byesuSecret != null then
      "!${pkgs.gnused}/bin/sed -n 's/^BYESU_API_KEY=//p' ${byesuSecret.path}"
    else
      "BYESU_API_KEY";

  plusvibeSecret = config.age.secrets.plusvibe-env or null;
  plusvibeKey =
    if plusvibeSecret != null then
      "!${pkgs.gnused}/bin/sed -n 's/^PLUSVIBE_API_KEY=//p' ${plusvibeSecret.path}"
    else
      "PLUSVIBE_API_KEY";

  refuselessSecret = config.age.secrets.refuseless-env or null;
  refuselessKey =
    if refuselessSecret != null then
      "!${pkgs.gnused}/bin/sed -n 's/^REFUSELESS_API_KEY=//p' ${refuselessSecret.path}"
    else
      "REFUSELESS_API_KEY";

  modelsYml = pkgs.writeText "models.yml" (
    builtins.toJSON {
      providers = {
        closerouter = {
          baseUrl = "https://api.closerouter.dev/v1";
          api = "openai-completions";
          apiKey = closerouterApiKey;
          discovery = {
            type = "openai-models-list";
          };
        };
        byesu = {
          baseUrl = "https://ru.byesu.com/v1";
          api = "openai-completions";
          apiKey = byesuKey;
          discovery = {
            type = "proxy";
          };
        };
        plusvibe = {
          baseUrl = "https://plusvibeapi.ru/v1";
          api = "openai-completions";
          apiKey = plusvibeKey;
          discovery = {
            type = "openai-models-list";
          };
        };
        refuseless = {
          baseUrl = "https://api.refuseless.com/v1";
          api = "openai-completions";
          apiKey = refuselessKey;
          discovery = {
            type = "openai-models-list";
          };
        };
      }
      // lib.optionalAttrs (llmLabileSecret != null) {
        llm-labile = {
          baseUrl = "https://llm.labile.cc/v1";
          api = "openai-completions";
          apiKey = llmLabileKey;
          discovery = {
            type = "litellm";
          };
          models = [
            {
              id = "gigaam-v4";
              name = "GigaAM v4 RNN-T";
              api = "openai-transcriptions";
            }
          ];
        };
      }
      // {
        inkling = {
          # baseUrl = "http://192.168.1.3:8195/v1";
          baseUrl = "http://pc:8195/v1";
          api = "openai-completions";
          auth = "none";
          discovery = {
            type = "openai-models-list";
          };
          modelOverrides = {
            inkling2-mini-ie = {
              input = [
                "text"
                "image"
              ];
              imageInputDecoder = "stb";
            };
          };
        };
        qwen35 = {
          baseUrl = "http://pc:8197/v1";
          api = "openai-completions";
          auth = "none";
          discovery = {
            type = "openai-models-list";
          };
        };
      };
    }
  );
in
modelsYml

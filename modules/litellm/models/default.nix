{ lib }:

let
  poolSize = 7;
  apiBase = "https://opencode.ai/zen/go/v1";
  tokenharborPoolSize = 13;
  tokenharborApiBase = "https://tokenharbor.ai/v1";
  prices = builtins.fromJSON (builtins.readFile ./prices.json);

  declaredGroups = [
    (import ./deepseek-v4.1-flash.nix)
    (import ./gpt-6-astra.nix)
    (import ./gpt-6-luna.nix)
    (import ./gpt-6.1-sol.nix)
    (import ./mimo-v2.6-pro.nix)
    (import ./stt.nix)
    (import ./tts.nix)
    (import ./th-deepseek-v4.1-flash.nix)
  ];

  zenGroupNames = map (group: group.name) (
    builtins.filter (group: group.provider == "opencode-go") declaredGroups
  );

  tokenharborGroupNames = map (group: group.name) (
    builtins.filter (group: group.provider == "tokenharbor") declaredGroups
  );

  priceOf =
    group:
    prices.models.${group.name} or (throw "modules/litellm/models/prices.json carries no entry for ${group.name}; sync-prices.py owns that file");

  withPrices =
    group:
    if group.provider != "opencode-go" then
      group
    else
      let
        price = priceOf group;
      in
      group
      // {
        inputCostPerToken = price.input;
        outputCostPerToken = price.output;
        cacheReadInputTokenCost = price.cacheRead;
        offPeakPricing =
          if price.offPeak == null then
            null
          else if group.offPeakPricing == null then
            throw "${group.name} carries off-peak rates in prices.json but no off-peak windows in its group file"
          else
            group.offPeakPricing
            // {
              input_cost_per_token = price.offPeak.input;
              output_cost_per_token = price.offPeak.output;
              cache_read_input_token_cost = price.offPeak.cacheRead;
            };
      };

  groups = map withPrices declaredGroups;

  sessionIdOf =
    index:
    let
      hex = builtins.hashString "sha256" "opencode-go session ${toString index}";
    in
    lib.concatStrings [
      (builtins.substring 0 8 hex)
      "-"
      (builtins.substring 8 4 hex)
      "-"
      (builtins.substring 12 4 hex)
      "-"
      (builtins.substring 16 4 hex)
      "-"
      (builtins.substring 20 12 hex)
    ];

  metadata =
    group:
    (
      if
        builtins.elem (group.mode or null) [
          "audio_transcription"
          "audio_speech"
        ]
      then
        {
          inherit (group) mode;
          cooldown_time = 0;
        }
        // lib.optionalAttrs ((group.mode or null) == "audio_speech") {
          health_check_voice = group.healthCheckVoice or "vivian";
        }
      else
        {
          max_input_tokens = group.maxInputTokens;
          max_output_tokens = group.maxOutputTokens;
          supports_reasoning = group.reasoningEffortLevels != [ ];
          reasoning_effort_levels = group.reasoningEffortLevels;
          supports_vision = group.supportsVision;
          supports_function_calling = group.supportsFunctionCalling;
          cooldown_time = 0;
        }
    )
    // lib.optionalAttrs (group ? accessGroups) {
      access_groups = group.accessGroups;
    };

  poolDeployment = group: index: {
    model_name = group.name;
    model_info =
      metadata group
      // {
        access_groups = [ "opencode-go" ];
        opencode_usage_metered = group.metered;
        pool = true;
      }
      // lib.optionalAttrs (group.offPeakPricing != null) {
        off_peak_pricing = group.offPeakPricing;
      };
    litellm_params = {
      model = group.upstream;
      api_base = apiBase;
      api_key = "os.environ/LITELLM_OPENCODE_GO_KEY_${toString (index + 1)}";
      extra_headers = {
        "x-opencode-session" = sessionIdOf (index + 1);
      };
      timeout = 900;
      stream_timeout = 120;
      max_retries = 0;
      num_retries = 0;
      input_cost_per_token = group.inputCostPerToken;
      output_cost_per_token = group.outputCostPerToken;
      cache_read_input_token_cost = group.cacheReadInputTokenCost;
    };
  };

  tokenharborPoolDeployment = group: index: {
    model_name = group.name;
    model_info =
      metadata group
      // {
        access_groups = [ "tokenharbor" ];
        pool = true;
      };
    litellm_params = {
      model = group.upstream;
      api_base = tokenharborApiBase;
      api_key = "os.environ/LITELLM_TOKENHARBOR_KEY_${toString (index + 1)}";
      timeout = 900;
      stream_timeout = 120;
      max_retries = 0;
      num_retries = 0;
      input_cost_per_token = group.inputCostPerToken;
      output_cost_per_token = group.outputCostPerToken;
      cache_read_input_token_cost = group.cacheReadInputTokenCost;
    };
  };

  directDeployment =
    group:
    let
      retries = group.retries or 0;
    in
    {
      model_name = group.name;
      model_info =
        metadata group
        // lib.optionalAttrs (group.provider == "chatgpt") {
          mode = "responses";
        };
      litellm_params = {
        model = group.upstream;
        timeout = 900;
        stream_timeout = group.streamTimeout or 60;
        max_retries = retries;
        num_retries = retries;
        input_cost_per_token = group.inputCostPerToken;
        output_cost_per_token = group.outputCostPerToken;
        cache_read_input_token_cost = group.cacheReadInputTokenCost;
      }
      // lib.optionalAttrs (group ? apiBase) {
        api_base = group.apiBase;
      }
      // lib.optionalAttrs (group ? apiKeyEnv) {
        api_key = group.apiKeyEnv;
      }
      // lib.optionalAttrs (group ? apiKey) {
        api_key = group.apiKey;
      };
    };

  deploymentsOf =
    group:
    if group.provider == "opencode-go" then
      lib.imap0 (index: _: poolDeployment group index) (lib.range 1 poolSize)
    else if group.provider == "tokenharbor" then
      lib.imap0 (index: _: tokenharborPoolDeployment group index) (lib.range 1 tokenharborPoolSize)
    else
      [ (directDeployment group) ];
in
{
  inherit poolSize;
  inherit groups;
  inherit zenGroupNames;
  inherit tokenharborGroupNames;

  modelList = lib.concatMap deploymentsOf groups;
}

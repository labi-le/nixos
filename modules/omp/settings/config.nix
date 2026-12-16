{ config, pkgs }:

let
  yaml = pkgs.formats.yaml { };
  baseConfig = {
    setupVersion = 2;
    encourageEdits = true;
    bashInterceptor.enabled = true;
    extensions = [ ];
    advisor.enabled = false;
    defaultThinkingLevel = "auto";
    memory.backend = "mnemopi";
    modelRoleStorage = "project";
    modelRoles.dictation =
      if config.age.secrets ? llm-labile-env then
        "llm-labile/naberius-gigaam"
      else
        "local/whisper-small";
    composer.tokenRate = true;
    tools = {
      xdev = true;
      xdevDocs = "catalog";
    };
    hideThinkingBlock = false;
    title.icons = "boring";
    mnemopi = {
      scoping = "per-project";
      embeddingVariant = "multilingual";
      polyphonicRecall = true;
      enhancedRecall = true;
      proactiveLinking = true;
    };
    autolearn.enabled = true;
    task = {
      eager = "default";
      enableLsp = true;
      maxRuntimeMs = 0;
      isolation.enabled = true;
    };
    secrets.enabled = true;
    lsp = {
      diagnosticsOnEdit = true;
      formatOnWrite = true;
    };
    edit.autoRepair.enabled = true;
    eval.js = false;
    providers = {
      autoThinkingMaxEffort = "max";
      streamFirstEventTimeoutSeconds = 180;
      streamIdleTimeoutSeconds = 90;
    };
    retry = {
      modelFallback = false;
      usageAwareFallback = false;
      waitForUsageReset = true;
      maxDelayMs = 0;
      maxRetries = 1000;
    };
    stt = {
      enabled = true;
      language = "ru";
      submitTrigger = "never";
    };
    spelling.autocomplete = "off";
  };
  configFile = yaml.generate "omp-config.yml" (baseConfig // (import ./compaction.nix));
in
configFile

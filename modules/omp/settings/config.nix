{ config, pkgs }:

let
  yaml = pkgs.formats.yaml { };
  baseConfig = {
    setupVersion = 2;
    bashInterceptor.enabled = true;
    extensions = [ ];
    advisor.enabled = false;
    defaultThinkingLevel = "auto";
    memory.backend = "mnemopi";
    modelRoleStorage = "project";
    prewalk.enabled = false;
    modelRoles.dictation =
      if config.age.secrets ? llm-labile-env then "llm-labile/gigaam-v4" else "local/whisper-small";
    composer.tokenRate = true;
    tools = {
      commands = true;
      commandDocs = "catalog";
    };
    hideThinkingBlock = false;
    display.shellVisualization = false;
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
      eager = "always";
      autoParallel = "on";
      maxConcurrency = 16;
      maxRecursionDepth = -1;
      maxIdleAgents = 0;
      maxRuntimeMs = 0;
      softRequestBudget = 0;
      enableEffort = true;
      prewalk = true;
      enableLsp = true;
      isolation.enabled = true;
    };
    secrets.enabled = "on";
    lsp = {
      diagnosticsOnEdit = true;
      formatOnWrite = true;
    };
    edit.autoRepair.enabled = true;
    eval.js = false;
    providers = {
      autoThinkingMaxEffort = "high";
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

let
  base = {
    provider = "byesu";
    apiBase = "https://ru.byesu.com/v1";
    apiKeyEnv = "os.environ/BYESU_API_KEY";
    retries = 0;
    streamTimeout = 300;
    inputCostPerToken = 0;
    outputCostPerToken = 0;
    cacheReadInputTokenCost = 0;
    maxInputTokens = 1048576;
    maxOutputTokens = 65536;
    reasoningEffortLevels = [
      "low"
      "medium"
      "high"
    ];
    supportsVision = true;
    supportsFunctionCalling = true;
  };
  group =
    name:
    base
    // {
      inherit name;
      upstream = "byesu/${name}";
    };
in
[
  (group "gemini-4-carbon-medium")
  (group "gemini-4-hydrogen-medium")
  (group "gemini-4-neon-medium")
]

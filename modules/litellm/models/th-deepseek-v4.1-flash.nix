{
  name = "th/deepseek-v4.1-flash";
  provider = "tokenharbor";
  upstream = "openai/deepseek-v4.1-flash:free";
  inputCostPerToken = 0;
  outputCostPerToken = 0;
  cacheReadInputTokenCost = 0;
  maxInputTokens = 1048576;
  maxOutputTokens = 8192;
  reasoningEffortLevels = [
    "low"
    "medium"
    "high"
  ];
  supportsVision = false;
  supportsFunctionCalling = true;
}

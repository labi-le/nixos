{
  name = "th/deepseek-v4.1-flash";
  provider = "tokenharbor";
  upstream = "openai/deepseek-v4.1-flash:free";
  inputCostPerToken = 1.5e-7;
  outputCostPerToken = 6.0e-7;
  cacheReadInputTokenCost = 3.0e-9;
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

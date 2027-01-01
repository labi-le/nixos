{
  name = "th/deepseek-v4.1-flash";
  provider = "tokenharbor";
  upstream = "openai/deepseek-v4.1-flash:free";
  discountFrom = "deepseek-v4.1-flash";
  discountFactor = 0.5;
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

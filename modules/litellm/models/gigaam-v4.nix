{
  name = "gigaam-v4";
  provider = "local";
  upstream = "openai/gigaam-v4";
  mode = "audio_transcription";
  apiBase = "http://host.docker.internal:8098/v1";
  apiKey = "local";
  inputCostPerToken = 0;
  outputCostPerToken = 0;
  cacheReadInputTokenCost = 0;
}

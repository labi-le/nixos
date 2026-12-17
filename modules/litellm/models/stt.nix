{
  name = "gigaam-v4";
  provider = "local";
  upstream = "openai/naberius";
  mode = "audio_transcription";
  accessGroups = [ "voice" ];
  apiBase = "http://host.docker.internal:8098/v1";
  apiKeyEnv = "os.environ/NABERIUS_API_KEY";
  inputCostPerToken = 0;
  outputCostPerToken = 0;
  cacheReadInputTokenCost = 0;
}

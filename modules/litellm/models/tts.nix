{
  name = "qwen3-tts";
  provider = "local";
  upstream = "openai/tts";
  mode = "audio_speech";
  accessGroups = [ "voice" ];
  apiBase = "http://host.docker.internal:8099/v1";
  apiKeyEnv = "os.environ/TTS_API_KEY";
  healthCheckVoice = "vivian";
  inputCostPerToken = 0;
  outputCostPerToken = 0;
  cacheReadInputTokenCost = 0;
}

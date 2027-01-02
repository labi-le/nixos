{
  extendedContext = true;
  compaction = {
    enabled = true;
    methodOrder = [
      "snapcompact"
      "remote"
      "soft"
    ];
    midTurnEnabled = true;
    dropUseless = true;
    thresholdPercent = 65;
    keepRecentTokens = 40000;
    idleEnabled = true;
    idleMethodOrder = [
      "spotlight"
      "snapcompact"
      "shake"
    ];
    idleThresholdTokens = 100000;
    idleTimeoutSeconds = 180;
  };
}

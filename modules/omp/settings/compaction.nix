{
  extendedContext = true;
  compaction = {
    enabled = true;
    methodOrder = [
      "snapcompact"
      "shake"
      "remote"
      "soft"
    ];
    midTurnEnabled = true;
    dropUseless = true;
    thresholdPercent = 60;
    keepRecentTokens = 40000;
    idleEnabled = true;
    idleThresholdTokens = 100000;
    idleTimeoutSeconds = 180;
  };
}

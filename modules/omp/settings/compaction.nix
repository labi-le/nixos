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
    thresholdPercent = 60;
    keepRecentTokens = 40000;
    idleEnabled = true;
    idleMethodOrder = [ "spotlight" ];
    idleThresholdTokens = 100000;
    idleTimeoutSeconds = 180;
  };
}

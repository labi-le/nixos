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
    thresholdPercent = 70;
    keepRecentTokens = 40000;
    idleEnabled = true;
    idleMethodOrder = [ "spotlight" ];
    idleThresholdTokens = 100000;
    idleTimeoutSeconds = 180;
  };
}

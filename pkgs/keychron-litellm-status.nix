{ keychronBacklight, pkgs, writers }:

writers.writePython3Bin "keychron-litellm-status" { flakeIgnore = [ "E501" ]; } ''
  import json
  import os
  import shlex
  import subprocess
  import sys

  SSH = "${pkgs.openssh}/bin/ssh"
  KEYCHRON_BACKLIGHT = "${keychronBacklight}/bin/keychron-backlight"
  PROMETHEUS_URL = "http://127.0.0.1:3020/api/v1/query"
  CACHE_NAME = "keychron-litellm-status-hue"
  METRIC_NAME = "keychron-litellm-status-metric"
  POWER_OFF_MARKER = "niri-power-off"
  HUE_GREEN = 85
  HUE_RED = 0
  SSH_TIMEOUT = 15
  DEFAULT_METRIC = "litellm"
  METRICS = {
      "litellm": '100 - avg(litellm_opencode_go_used_percent{window="monthly"})',
      "openrgb": None,
  }


  def runtime_path(name):
      runtime = os.environ.get("XDG_RUNTIME_DIR", "/tmp")
      return os.path.join(runtime, name)


  def query_value(query):
      remote = shlex.join(
          [
              "curl",
              "-fsS",
              "--max-time",
              "10",
              PROMETHEUS_URL,
              "--data-urlencode",
              "query=" + query,
          ]
      )
      try:
          proc = subprocess.run(
              [
                  SSH,
                  "-o",
                  "BatchMode=yes",
                  "-o",
                  "ConnectTimeout=3",
                  "pet",
                  remote,
              ],
              capture_output=True,
              text=True,
              timeout=SSH_TIMEOUT,
          )
      except (OSError, subprocess.TimeoutExpired):
          return None
      if proc.returncode != 0:
          return None
      try:
          payload = json.loads(proc.stdout)
      except ValueError:
          return None
      if payload.get("status") != "success":
          return None
      results = payload.get("data", {}).get("result", [])
      if not results:
          return None
      try:
          return float(results[0]["value"][1])
      except (KeyError, IndexError, TypeError, ValueError):
          return None


  def query_free_percent(metric):
      if metric == "openrgb":
          return 0.0
      value = query_value(METRICS[metric])
      if value is None:
          return None
      return min(100.0, max(0.0, value))


  def apply_color(hue):
      try:
          proc = subprocess.run(
              [KEYCHRON_BACKLIGHT, "color", str(hue), "255"],
              capture_output=True,
              timeout=5,
          )
      except (OSError, subprocess.TimeoutExpired):
          return False
      return proc.returncode == 0


  def read_effect():
      try:
          proc = subprocess.run(
              [KEYCHRON_BACKLIGHT, "effect"],
              capture_output=True,
              text=True,
              timeout=5,
          )
      except (OSError, subprocess.TimeoutExpired):
          return None
      if proc.returncode != 0:
          return None
      try:
          return int(proc.stdout.strip())
      except ValueError:
          return None


  def cache_path():
      return runtime_path(CACHE_NAME)


  def read_hue():
      try:
          with open(cache_path(), encoding="utf-8") as handle:
              value = int(handle.read().strip())
      except (OSError, ValueError):
          return None
      if 0 <= value <= 255:
          return value
      return None


  def write_hue(hue):
      path = cache_path()
      tmp = path + ".tmp"
      try:
          with open(tmp, "w", encoding="utf-8") as handle:
              handle.write(str(hue))
          os.replace(tmp, path)
      except OSError:
          try:
              os.unlink(tmp)
          except OSError:
              pass


  def read_metric():
      try:
          with open(runtime_path(METRIC_NAME), encoding="utf-8") as handle:
              name = handle.read().strip()
      except OSError:
          return DEFAULT_METRIC
      return name if name in METRICS else DEFAULT_METRIC


  def write_metric(name):
      path = runtime_path(METRIC_NAME)
      tmp = path + ".tmp"
      try:
          with open(tmp, "w", encoding="utf-8") as handle:
              handle.write(name)
          os.replace(tmp, path)
      except OSError:
          try:
              os.unlink(tmp)
          except OSError:
              pass


  def restore():
      hue = read_hue()
      if hue is not None and apply_color(hue):
          return 0
      try:
          subprocess.run(
              [KEYCHRON_BACKLIGHT, "on"],
              capture_output=True,
              timeout=5,
          )
      except (OSError, subprocess.TimeoutExpired):
          pass
      return 0


  def hue_for_current_metric():
      free = query_free_percent(read_metric())
      if free is None:
          return None
      return round(HUE_RED + (HUE_GREEN - HUE_RED) * free / 100.0)


  def apply_metric_now():
      hue = hue_for_current_metric()
      if hue is None:
          return 0
      if apply_color(hue):
          write_hue(hue)
      return 0


  def refresh():
      if os.path.exists(runtime_path(POWER_OFF_MARKER)):
          return 0
      hue = hue_for_current_metric()
      if hue is None:
          return 0
      effect = read_effect()
      if effect is None:
          return 0
      if effect != 1:
          write_hue(hue)
          return 0
      if apply_color(hue):
          write_hue(hue)
      return 0


  def set_metric(name):
      if name not in METRICS:
          print("unknown metric: %s" % name, file=sys.stderr)
          return 2
      write_metric(name)
      return apply_metric_now()


  def next_metric():
      names = list(METRICS)
      name = names[(names.index(read_metric()) + 1) % len(names)]
      return set_metric(name)


  def main():
      argv = sys.argv[1:]
      if not argv:
          return refresh()
      if argv == ["restore"]:
          return restore()
      if argv == ["next"]:
          return next_metric()
      if argv == ["list"]:
          print("\n".join(METRICS))
          return 0
      if argv == ["show"]:
          print(read_metric())
          return 0
      if len(argv) == 2 and argv[0] == "use":
          return set_metric(argv[1])
      print("usage: keychron-litellm-status [restore|next|list|show|use <metric>]", file=sys.stderr)
      return 2


  if __name__ == "__main__":
      sys.exit(main())
''

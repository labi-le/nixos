import argparse
import json
import os
import subprocess
import sys
import tempfile

METRIC_PATH = os.environ.get(
    "LITELLM_POOL_TOKENS_METRIC_PATH",
    "/var/lib/prometheus-node-textfile-collector/litellm-pool-tokens.prom",
)
DB_CONTAINER = os.environ.get("LITELLM_DB_CONTAINER", "litellm-db")
DB_USER = os.environ.get("LITELLM_DB_USER", "litellm")
DB_NAME = os.environ.get("LITELLM_DB_NAME", "litellm")


def load_groups(path):
    with open(path, encoding="utf-8") as handle:
        groups = json.load(handle)
    if not isinstance(groups, list) or not all(
        isinstance(name, str) and name for name in groups
    ):
        raise ValueError(f"{path}: expected a JSON list of non-empty model group names")
    return groups


def escaped(value):
    return str(value).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def sql_literal(value):
    return "'" + value.replace("'", "''") + "'"


def spend_query(groups):
    names = ", ".join(sql_literal(name) for name in groups)
    return f"""
SELECT model_group,
       COALESCE(sum(total_tokens) FILTER (
         WHERE "startTime" >= date_trunc('day', now() AT TIME ZONE 'Europe/Moscow') AT TIME ZONE 'Europe/Moscow'
       ), 0),
       COALESCE(sum(total_tokens), 0)
FROM "LiteLLM_SpendLogs"
WHERE model_group IN ({names})
  AND "startTime" >= date_trunc('month', now() AT TIME ZONE 'Europe/Moscow') AT TIME ZONE 'Europe/Moscow'
GROUP BY model_group;
"""


def query_totals(groups):
    command = [
        "docker",
        "exec",
        DB_CONTAINER,
        "psql",
        "-U",
        DB_USER,
        "-d",
        DB_NAME,
        "-At",
        "-F",
        "|",
        "-v",
        "ON_ERROR_STOP=1",
        "-c",
        spend_query(groups),
    ]
    result = subprocess.run(command, capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(
            result.stderr.strip() or f"psql exited with status {result.returncode}"
        )
    totals = {}
    for line in result.stdout.splitlines():
        if not line:
            continue
        group, day, month = line.split("|")
        totals[group] = (int(day), int(month))
    return totals


def render(groups, totals):
    lines = [
        "# HELP litellm_opencode_go_tokens Tokens spent by the OpenCode Go pool in the current calendar window in Europe/Moscow.",
        "# TYPE litellm_opencode_go_tokens gauge",
    ]
    for group in groups:
        day, month = totals.get(group, (0, 0))
        label = f'model_group="{escaped(group)}"'
        lines.append(f'litellm_opencode_go_tokens{{{label},window="day"}} {day}')
        lines.append(f'litellm_opencode_go_tokens{{{label},window="month"}} {month}')
    lines.append("")
    return "\n".join(lines)


def write_metric(text):
    directory = os.path.dirname(METRIC_PATH)
    os.makedirs(directory, exist_ok=True)
    handle, tmp = tempfile.mkstemp(prefix=".litellm-pool-tokens.", dir=directory)
    with os.fdopen(handle, "w", encoding="utf-8") as out:
        os.fchmod(out.fileno(), 0o644)
        out.write(text)
    os.replace(tmp, METRIC_PATH)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--groups",
        required=True,
        help="JSON file with the opencode-go model group names",
    )
    parser.add_argument(
        "--stdout",
        action="store_true",
        help="print the exposition instead of writing it",
    )
    args = parser.parse_args()

    try:
        groups = load_groups(args.groups)
        totals = query_totals(groups)
        text = render(groups, totals)
        if args.stdout:
            print(text, end="")
        else:
            write_metric(text)
    except (OSError, ValueError, RuntimeError) as failure:
        print(f"litellm pool tokens exporter: {failure}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

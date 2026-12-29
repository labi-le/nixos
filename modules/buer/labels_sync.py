#!/usr/bin/env python3

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request


def post_labels(base_url: str, token: str, repo: str, dry_run: bool) -> list[dict]:
    deadline = time.monotonic() + 180
    while True:
        request = urllib.request.Request(
            f"{base_url}/api/setup/repos/{repo}/labels",
            data=json.dumps({"dry_run": dry_run}).encode(),
            headers={
                "Content-Type": "application/json",
                "X-Robomp-Replay-Token": token,
            },
            method="POST",
        )
        try:
            with urllib.request.urlopen(request, timeout=120) as response:
                return json.load(response).get("labels", [])
        except urllib.error.HTTPError:
            raise
        except (urllib.error.URLError, OSError):
            if time.monotonic() >= deadline:
                raise
            time.sleep(2)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--base-url", required=True)
    parser.add_argument("--repos", required=True)
    args = parser.parse_args()

    token = os.environ.get("ROBOMP_REPLAY_TOKEN")
    if not token:
        print("ROBOMP_REPLAY_TOKEN is not set", file=sys.stderr)
        return 1

    failed = 0
    for repo in (item.strip() for item in args.repos.split(",") if item.strip()):
        try:
            preview = post_labels(args.base_url, token, repo, dry_run=True)
            if not any(row.get("action") == "create" for row in preview):
                continue
            result = post_labels(args.base_url, token, repo, dry_run=False)
            created = [row["name"] for row in result if row.get("action") == "create"]
            if created:
                print(f"{repo}: created {len(created)} labels", flush=True)
        except Exception as exc:
            failed += 1
            print(f"{repo}: label sync failed: {exc}", file=sys.stderr, flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())

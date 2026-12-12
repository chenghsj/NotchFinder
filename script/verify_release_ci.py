"""Require the newest push run of ci.yml for the release tag and commit."""

import json
import subprocess
import sys
import time


def latest_run(repo, tag, commit):
    endpoint = f"repos/{repo}/actions/workflows/ci.yml/runs?event=push&head_sha={commit}&per_page=100"
    runs = json.loads(subprocess.check_output(["gh", "api", endpoint]))["workflow_runs"]
    # The workflow sets run-name from the full ref, including the refs/tags/ prefix.
    matches = (
        run for run in runs
        if run["event"] == "push" and run["head_sha"] == commit
        and run.get("display_title") == f"CI refs/tags/{tag}"
        and run.get("head_branch") in (tag, None)
    )
    return max(matches, key=lambda run: (run["run_number"], run.get("run_attempt", 1)), default=None)


def verify(repo, tag, commit):
    for attempt in range(10):
        run = latest_run(repo, tag, commit)
        if run is not None:
            break
        if attempt < 9:
            time.sleep(3)
    if run is None:
        sys.exit(f"No push CI run found for {tag} ({commit}). Push the release tag first.")

    if run["status"] != "completed":
        print(f"Waiting for CI on {tag} ({run['html_url']})", file=sys.stderr)
        subprocess.run(["gh", "run", "watch", str(run["id"]), "--repo", repo, "--exit-status"], check=True)
        # A newer run may already have superseded the one we just watched.
        run = latest_run(repo, tag, commit)

    if not run or run["status"] != "completed" or run["conclusion"] != "success":
        detail = f"{run['conclusion'] or run['status']} ({run['html_url']})" if run else "missing"
        sys.exit(f"Refusing to sign {tag}. Latest tag CI result is {detail}.")
    print(f"Verified CI for {tag} ({run['html_url']}).", file=sys.stderr)


if __name__ == "__main__":
    verify(*sys.argv[1:])

"""Retry a completed Actions attempt only for hosted Mac acquisition failures."""

import json
import os
import subprocess
from pathlib import Path
from urllib.parse import quote

MAX_ATTEMPTS = 6
NO_RUNNER = "The job was not acquired by Runner of type hosted"


def github(path, method="GET"):
    endpoint = f"repos/{os.environ['GITHUB_REPOSITORY']}/{path}"
    result = subprocess.check_output(["gh", "api", "--method", method, endpoint])
    if method == "GET":
        return json.loads(result)


def retry(run, api, label):
    if run["conclusion"] not in ("failure", "cancelled"):
        return "No failed jobs."

    root = f"actions/runs/{run['id']}"
    attempt = run["run_attempt"]
    page = api(f"{root}/attempts/{attempt}/jobs?per_page=100")
    jobs = page["jobs"]
    if (
        not jobs
        or len(jobs) != page["total_count"]
        or any(j["status"] != "completed" for j in jobs)
    ):
        raise SystemExit("Incomplete job list. Refusing to retry.")

    # The endpoint retries ALL unsuccessful jobs, including any real failure.
    pending = [job for job in jobs if job["conclusion"] != "success"]
    if (
        run.get("path") == ".github/workflows/publish.yml"
        and run["event"] == "workflow_dispatch"
        and run["head_branch"] == "main"
    ):
        # The manual draft path and downstream release jobs are skipped when
        # the Mac matrix leg cannot start. None is a reason to retry by itself.
        pending = [
            job
            for job in pending
            if job["conclusion"] != "skipped"
            or job["name"]
            not in (
                "Stage local draft",
                "Verify archives",
                "Test verified Mac archive",
                "Sign archives",
                "Publish release",
            )
        ]
    if not pending:
        return "No failed jobs."
    for job in pending:
        if (
            job["conclusion"] != "cancelled"
            or job["steps"] != []
            or job["runner_id"] != 0
            or job["labels"] != [label]
        ):
            return "A job started, failed, or used a different runner."
        # A newer push can also cancel a queued job with no steps.
        annotations = api(f"check-runs/{job['id']}/annotations")
        if not any(note["message"].startswith(NO_RUNNER) for note in annotations):
            return "GitHub did not report a hosted runner acquisition timeout."

    # Re-read the run and head in case someone retried it or pushed while we waited.
    live = api(root)
    if live["status"] != "completed" or live["run_attempt"] != attempt:
        return "A newer attempt has started."
    if run["event"] == "pull_request" and len(run["pull_requests"]) == 1:
        pr = api(f"pulls/{run['pull_requests'][0]['number']}")
        if pr["state"] != "open" or pr["head"]["sha"] != run["head_sha"]:
            return "The pull request closed or moved."
    elif run["event"] == "workflow_dispatch":
        branch = api("branches/" + quote(run["head_branch"], safe=""))
        if branch["commit"]["sha"] != run["head_sha"]:
            return "The dispatched branch moved."
    else:
        return "No unique pull request or dispatched branch."

    if attempt >= MAX_ATTEMPTS:
        raise SystemExit(f"::error::No hosted Mac runner after {attempt} attempts.")
    api(f"{root}/rerun-failed-jobs", method="POST")
    return f"Requested attempt {attempt + 1} of {MAX_ATTEMPTS} for unassigned jobs."


if __name__ == "__main__":
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    print(retry(event["workflow_run"], github, "xcode-27"))

"""Exercise GitHub's recorded job states and the only permitted write."""

import json
import unittest
from pathlib import Path
from unittest.mock import Mock, call

from ci.retry_macos import retry


class RetryTests(unittest.TestCase):
    def setUp(self):
        # Projected REST responses. Nonempty step lists retain just the first
        # step. Attempts 1-4 shared the same hosted acquisition annotation.
        self.data = json.loads(Path(__file__).with_name("macos-jobs.json").read_text())
        self.run = self.data["run"]
        self.root = f"actions/runs/{self.run['id']}"
        self.page = self.data["attempts"][0]
        self.job = self.page["jobs"][1]
        self.responses = {
            self.root: self.run.copy(),
            "pulls/5": self.data["pull"],
            "branches/wt%2Fdarwin-stage1-trial": self.data["branch"],
        }
        self.api = Mock(side_effect=self.answer)

    def answer(self, path, method="GET"):
        if method == "POST":
            self.assertEqual(path, self.root + "/rerun-failed-jobs")
            return
        self.assertEqual(method, "GET")
        if path == f"{self.root}/attempts/{self.run['run_attempt']}/jobs?per_page=100":
            return self.page
        if path == f"check-runs/{self.job['id']}/annotations":
            return self.data["unassigned"]
        return self.responses[path]

    def check(self, expected=False, label="xcode-27"):
        self.api.reset_mock()
        retry(self.run, self.api, label)
        writes = [
            c for c in self.api.call_args_list if c.kwargs.get("method") == "POST"
        ]
        expected_call = call(self.root + "/rerun-failed-jobs", method="POST")
        self.assertEqual(writes, [expected_call] if expected else [])

    def test_toolchains_52175732774(self):
        for n, page in enumerate(self.data["attempts"], 1):
            with self.subTest(attempt=n):
                self.page = page
                self.job = next(
                    (j for j in page["jobs"] if j["conclusion"] == "cancelled"), None
                )
                self.run.update(
                    run_attempt=n, conclusion="success" if n == 5 else "failure"
                )
                self.responses[self.root] = self.run.copy()
                self.check(expected=n < 5)

    def test_single_job_and_last_retry(self):
        self.page.update(total_count=1, jobs=[self.job])
        self.run.update(run_attempt=5, conclusion="cancelled")
        self.responses[self.root] = self.run.copy()
        self.check(expected=True)

    def test_exhausted(self):
        self.run["run_attempt"] = self.responses[self.root]["run_attempt"] = 6
        with self.assertRaisesRegex(SystemExit, "6 attempts"):
            self.check()
        self.assertFalse(
            any(c.kwargs.get("method") == "POST" for c in self.api.call_args_list)
        )

    def test_recorded_cancellations_and_failure(self):
        # shipkit runs 48202634154, 51973663203 and 47361268716.
        for job in self.data["shipkit"]:
            with self.subTest(job=job["id"]):
                self.page.update(total_count=1, jobs=[job])
                self.job = job
                if job["steps"] == []:
                    self.data["unassigned"] = self.data["replaced"]
                self.check(label="macos-26")
                if job["steps"]:
                    self.assertEqual(self.api.call_count, 1)

    def test_mixed_failure_does_not_restart_anything(self):
        self.page["jobs"][0]["conclusion"] = "failure"
        self.check()

    def test_each_marker_is_required(self):
        for field, value in (
            ("steps", [{"name": "Set up job"}]),
            ("steps", None),
            ("runner_id", 1),
            ("conclusion", "failure"),
            ("labels", ["ubuntu-latest"]),
        ):
            with self.subTest(field=field, value=value):
                self.page["jobs"][1] = {**self.job, field: value}
                self.check()

    def test_cancelled_in_queue_without_acquisition_error(self):
        self.data["unassigned"] = []
        self.check()

    def test_superseded_or_closed_pr(self):
        self.data["pull"]["head"]["sha"] = "a" * 40
        self.check()
        self.data["pull"]["head"]["sha"] = self.run["head_sha"]
        self.data["pull"]["state"] = "closed"
        self.check()

    def test_ambiguous_source_is_not_retried(self):
        for prs in ([], [{"number": 5}, {"number": 6}]):
            self.run["pull_requests"] = prs
            self.check()
        self.run["event"] = "push"
        self.check()

    def test_manual_dispatch_tracks_the_branch(self):
        self.run.update(event="workflow_dispatch", pull_requests=[])
        self.responses[self.root] = self.run.copy()
        self.check(expected=True)
        self.data["branch"]["commit"]["sha"] = "b" * 40
        self.check()

    def test_late_delivery_or_rerun_already_started(self):
        self.responses[self.root]["run_attempt"] += 1
        self.check()
        self.responses[self.root] = dict(self.run, status="in_progress")
        self.check()

    def test_incomplete_jobs_never_authorize_a_write(self):
        for page in (
            {"total_count": 0, "jobs": []},
            dict(self.page, total_count=101),
            {"total_count": 1, "jobs": [dict(self.job, status="queued")]},
        ):
            self.page = page
            with self.assertRaisesRegex(SystemExit, "Incomplete"):
                self.check()
            self.assertEqual(self.api.call_count, 1)

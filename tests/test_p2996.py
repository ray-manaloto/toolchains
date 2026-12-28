"""Decisions about upstream changes and release pins, using synthetic responses."""

import json
import os
import tomllib
import unittest
from unittest.mock import patch

from ci import p2996

OLD = "a" * 40
NEW = "b" * 40
RECIPE = f"""[tool]
name = "clang-p2996"
version = "21.20261103.0"
bin = ["clang", "clang++"]
[source]
commit = "{OLD}"
[iwyu]
commit = "{"c" * 40}"
version = "0.25"
"""


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        env = patch.dict(os.environ, GITHUB_SHA="d" * 40)
        env.start()
        self.addCleanup(env.stop)
        self.tip = {
            "sha": NEW,
            "commit": {"committer": {"date": "2026-12-22T01:00:18Z"}},
        }
        self.record = {"commit": OLD}
        self.tags = ["other-v1.2.3", "clang-p2996-v21.20261103.0"]
        self.status = "ahead"
        self.llvm = "set(LLVM_VERSION_MAJOR 21)"
        self.runs = []
        self.sent = []
        gh = patch.object(p2996, "gh", side_effect=self.reply)
        gh.start()
        self.addCleanup(gh.stop)

    def reply(self, *args):
        if args[:2] == ("release", "download"):
            self.assertEqual(args[2], self.tags[-1])
            return json.dumps(self.record)
        if args[:2] == ("workflow", "run"):
            self.sent.append(args)
            return ""
        self.assertEqual(args[0], "api")
        if args[1].endswith("/commits/p2996"):
            return json.dumps(self.tip)
        if "/contents/cmake/Modules/LLVMVersion.cmake" in args[1]:
            self.assertTrue(args[1].endswith("?ref=" + NEW))
            return self.llvm
        if "/compare/" in args[1]:
            self.assertIn(f"{OLD}...{NEW}", args[1])
            return self.status
        if "/releases?" in args[1]:
            return "\n".join(self.tags)
        if "/workflows/publish.yml/runs?" in args[1]:
            runs = [
                {"event": "workflow_dispatch", "head_branch": "main", **r}
                for r in self.runs
            ]
            pages = [
                {"workflow_runs": runs[start : start + 100]}
                for start in range(0, max(1, len(runs)), 100)
            ]
            if "--paginate" not in args:
                pages = pages[:1]
            return json.dumps(pages if "--slurp" in args else pages[0])
        self.fail(args)

    def test_latest_only_and_pin_isolation(self):
        request = p2996.candidate(RECIPE)
        self.assertEqual(
            request,
            {
                "tool": "clang-p2996",
                "version": "21.20261222.0",
                "source": NEW,
                "tag": "clang-p2996-v21.20261222.0",
                "bin": "clang clang++",
            },
        )
        expected = tomllib.loads(RECIPE)
        expected["source"]["commit"] = NEW
        expected["tool"]["version"] = request["version"]
        self.assertEqual(tomllib.loads(p2996.render(RECIPE, request)), expected)
        p2996.watch(RECIPE)
        self.assertEqual(len(self.sent), 1)
        self.assertIn("main", self.sent[0])
        self.assertIn("source=" + NEW, self.sent[0])

    def test_published_and_attempted_heads_do_not_dispatch(self):
        for record in ({"commit": NEW}, {"source": {"commit": NEW}}):
            self.record = record
            p2996.watch(RECIPE)
        self.record = {"source": {"commit": OLD}}
        self.runs = [
            {
                "display_title": "Build clang-p2996 " + NEW,
                "head_sha": "d" * 40,
                "status": "completed",
                "conclusion": "failure",
            }
        ]
        p2996.watch(RECIPE)
        self.runs = [
            {"display_title": "Build clang-p2996 " + OLD, "status": "in_progress"}
        ]
        p2996.watch(RECIPE)
        self.assertEqual(self.sent, [])

    def test_a_fixed_recipe_can_pick_up_an_unpublished_commit(self):
        self.runs = [
            {
                "display_title": "Build clang-p2996 " + NEW,
                "head_sha": "e" * 40,
                "status": "completed",
                "conclusion": "failure",
            }
        ]
        p2996.watch(RECIPE)
        self.assertEqual(len(self.sent), 1)

    def test_failure_on_either_side_of_a_page_break_is_not_retried(self):
        other = {"display_title": "Publish local draft", "status": "completed"}
        failed = {
            "display_title": "Build clang-p2996 " + NEW,
            "head_sha": "d" * 40,
            "status": "completed",
            "conclusion": "failure",
        }
        for position in (100, 101):
            with self.subTest(position=position):
                self.runs = [other] * (position - 1) + [failed]
                p2996.watch(RECIPE)
                self.assertEqual(self.sent, [])

    def test_only_main_dispatches_hold_the_watcher(self):
        self.runs = [
            {"head_branch": "trial", "status": "queued"},
            {"event": "pull_request", "status": "in_progress"},
        ]
        p2996.watch(RECIPE)
        self.assertEqual(len(self.sent), 1)

    def test_manual_rebuild_cannot_move_the_published_source_backwards(self):
        self.tags.append("clang-p2996-v21.20261222.1")
        self.record = {"source": {"commit": OLD}}
        p2996.checked_baseline(OLD)
        p2996.checked_baseline(NEW)
        for status in ("behind", "diverged"):
            with self.subTest(status=status), self.assertRaises(SystemExit):
                self.status = status
                p2996.checked_baseline(NEW)
        with self.assertRaises(SystemExit):
            p2996.checked_baseline(OLD[:8])

    def test_next_same_day_rebuild_is_numeric(self):
        self.tags.extend(["clang-p2996-v21.20261222.9", "clang-p2996-v21.20261222.10"])
        self.assertEqual(p2996.candidate(RECIPE)["version"], "21.20261222.11")

    def test_stale_or_malformed_sources_cannot_dispatch(self):
        self.status = "diverged"
        with self.assertRaises(SystemExit):
            p2996.watch(RECIPE)
        self.status = "ahead"
        self.record = {"commit": OLD[:8]}
        with self.assertRaises(SystemExit):
            p2996.watch(RECIPE)
        self.record = {"commit": OLD}
        self.tip["sha"] = NEW + "\n"
        with self.assertRaises(SystemExit):
            p2996.watch(RECIPE)
        self.assertEqual(self.sent, [])

    def test_no_backdated_version_or_unknown_llvm_major(self):
        self.llvm = "set(LLVM_VERSION_MAJOR 22)"
        with self.assertRaises(SystemExit):
            p2996.watch(RECIPE)
        self.llvm = "set(LLVM_VERSION_MAJOR 21)"
        for tag in ("clang-p2996-v21.20261223.0", "clang-p2996-v22.20261221.0"):
            with self.subTest(tag=tag), self.assertRaises(SystemExit):
                self.tags[-1] = tag
                p2996.watch(RECIPE)
        self.assertEqual(self.sent, [])

    def test_unexpected_input_or_moved_tip_cannot_prepare(self):
        request = p2996.candidate(RECIPE)
        for key in ("source", "tag", "tool", "version", "bin"):
            with self.subTest(key=key), self.assertRaises(SystemExit):
                p2996.prepare(RECIPE, dict(request, **{key: "changed"}))
        self.record = {"source": {"commit": NEW}}
        with self.assertRaises(SystemExit):
            p2996.prepare(RECIPE, request)

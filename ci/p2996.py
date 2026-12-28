"""Select one upstream tip, and reproduce the dispatch in every clean checkout."""

import json
import os
import re
import subprocess
import sys
import tomllib
from datetime import datetime
from pathlib import Path

REPO = "ray-manaloto/toolchains"
UPSTREAM = "repos/bloomberg/clang-p2996"
PINS = Path("clang-p2996/pins.toml")


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True).strip()


def checked_baseline(new):
    """Allow a rebuild of the highest published source or a descendant."""
    tags = gh(
        "api",
        f"repos/{REPO}/releases?per_page=100",
        "--paginate",
        "--jq",
        ".[] | select(.draft == false and .prerelease == false) | .tag_name",
    )
    releases = {
        tuple(map(int, m.groups())): tag
        for tag in tags.splitlines()
        if (m := re.fullmatch(r"clang-p2996-v(\d+)\.(\d{8})\.(\d+)", tag))
    }
    if not releases:
        raise SystemExit("Missing published clang-p2996 baseline.")
    latest = max(releases)
    manifest = json.loads(
        gh(
            "release",
            "download",
            releases[latest],
            "--repo",
            REPO,
            "--pattern",
            "clang-p2996-*-linux-amd64.manifest.json",
            "--output",
            "-",
        )
    )
    # The original release predates the recipe port and used top-level commit.
    old = manifest.get("source", manifest)["commit"]
    if not all(re.fullmatch("[a-f0-9]{40}", sha) for sha in (old, new)):
        raise SystemExit("Expected two full source commits.")
    if (
        old != new
        and gh("api", f"{UPSTREAM}/compare/{old}...{new}?per_page=1", "--jq", ".status")
        != "ahead"
    ):
        raise SystemExit("Source is behind or diverged from the published compiler.")
    return latest, old


def candidate(recipe):
    tip = json.loads(gh("api", f"{UPSTREAM}/commits/p2996"))
    new = tip["sha"]
    latest, old = checked_baseline(new)
    if old == new:
        return {}

    tool = tomllib.loads(recipe)["tool"]
    major = int(tool["version"].split(".")[0])
    day = int(
        datetime.fromisoformat(tip["commit"]["committer"]["date"]).strftime("%Y%m%d")
    )
    if major != latest[0] or day < latest[1]:
        raise SystemExit("Unexpected release series or backdated commit.")
    llvm = gh(
        "api",
        f"{UPSTREAM}/contents/cmake/Modules/LLVMVersion.cmake?ref={new}",
        "-H",
        "Accept: application/vnd.github.raw+json",
    )
    if not re.search(rf"(?m)^\s*set\(LLVM_VERSION_MAJOR\s+{major}\)\s*$", llvm):
        raise SystemExit("Check IWYU and the recipe before changing LLVM major.")
    version = f"{major}.{day}.{latest[2] + 1 if day == latest[1] else 0}"
    print(
        f"Upstream changes: https://github.com/bloomberg/clang-p2996/compare/{old}...{new}"
    )
    return {
        "tool": tool["name"],
        "version": version,
        "source": new,
        "tag": f"clang-p2996-v{version}",
        "bin": " ".join(tool["bin"]),
    }


def watch(recipe):
    request = candidate(recipe)
    if not request:
        print("Already published.")
        return
    # Do not turn the 15-minute poll into retries of real build failures.
    # Filter locally. GitHub caps filtered workflow history at 1,000 results.
    pages = json.loads(
        gh(
            "api",
            f"repos/{REPO}/actions/workflows/publish.yml/runs?per_page=100",
            "--paginate",
            "--slurp",
        )
    )
    for page in pages:
        for run in page["workflow_runs"]:
            if run["event"] != "workflow_dispatch" or run["head_branch"] != "main":
                continue
            if run["status"] != "completed" or (
                run["display_title"] == "Build clang-p2996 " + request["source"]
                and run["head_sha"] == os.environ["GITHUB_SHA"]
            ):
                print(
                    "Already attempted this source and recipe or a release is running."
                )
                return
    fields = [arg for k, v in request.items() for arg in ("-f", f"{k}={v}")]
    print(
        gh("workflow", "run", "publish.yml", "--repo", REPO, "--ref", "main", *fields)
    )


def render(recipe, request):
    # Keep comments and every other pin. Parse back and check the complete result.
    expected = tomllib.loads(recipe)
    for section, key, value in (
        ("source", "commit", request["source"]),
        ("tool", "version", request["version"]),
    ):
        old = expected[section][key]
        recipe = recipe.replace(f'{key} = "{old}"', f'{key} = "{value}"', 1)
        expected[section][key] = value
    if tomllib.loads(recipe) != expected:
        raise SystemExit("Could not reproduce the requested pins.")
    return recipe


def prepare(recipe, request):
    if not request or candidate(recipe) != request:
        raise SystemExit(
            "The upstream tip, release or recipe changed. Refusing this dispatch."
        )
    return render(recipe, request)


if __name__ == "__main__":
    if sys.argv[1:] == ["watch"]:
        watch(PINS.read_text())
    elif sys.argv[1:] == ["prepare"]:
        event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
        PINS.write_text(prepare(PINS.read_text(), event["inputs"]))
    elif sys.argv[1:] == ["check-rebuild"]:
        checked_baseline(os.environ["DRAFT_SOURCE"])
    else:
        raise SystemExit("Expected watch, prepare or check-rebuild.")

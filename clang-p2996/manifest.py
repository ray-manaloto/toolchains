"""Verify a packed clang-p2996 archive and write its manifest (stdlib only).

usage: python3 -I manifest.py <platform> <archive.tar.zst> <manifest.json>

Checks, in one streaming pass through `zstd -dc`:
  * the archive has exactly one top-level directory, named like the archive;
  * every `bin` name in pins.toml resolves to exactly one shallowest match, the
    way packslip resolves it (an ambiguous or missing name fails here, not after
    signing).
Then writes the manifest: pins, patches, archive digest and size, and where each
bin name resolved. The manifest is a build record; publish.yml signs only the archive.
"""

import hashlib
import json
import os
import posixpath
import subprocess
import sys
import tarfile
import tomllib
from pathlib import Path

here = Path(__file__).resolve().parent


def sha256_of(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def resolve_bins(members: list[str], bins: list[str]) -> dict[str, str]:
    """Map each bin name to its shallowest match; fail if absent or tied."""
    found = {}
    for name in bins:
        matches = sorted(
            (m for m in members if posixpath.basename(m) == name),
            key=lambda m: (m.count("/"), m),
        )
        if not matches:
            raise SystemExit(f"FAIL: bin {name!r} matches nothing in the archive")
        depth = matches[0].count("/")
        shallow = [m for m in matches if m.count("/") == depth]
        if len(shallow) != 1:
            raise SystemExit(f"FAIL: bin {name!r} is ambiguous at depth {depth}: {shallow}")
        found[name] = shallow[0]
    return found


def resolve_link(seen: str, linkname: str, dirs: set):
    """Where a symlink at `seen` points, walking components: every intermediate one
    must be a real directory in the archive. None if it cannot be followed."""
    if linkname.startswith("/") or linkname.endswith(("/", "/.", "/..")) or linkname in (".", ".."):
        return None
    cur = posixpath.dirname(seen)
    parts = [p for p in linkname.split("/") if p not in ("", ".")]
    for i, part in enumerate(parts):
        cur = posixpath.dirname(cur) if part == ".." else posixpath.join(cur, part)
        if i < len(parts) - 1 and cur not in dirs:
            return None
    return cur


def check_runnable(name: str, path: str, entries: dict, dirs: set) -> None:
    """Follow links inside the archive; the end must be an executable regular file."""
    seen = path
    for _ in range(20):
        kind, linkname, mode = entries.get(seen, (None, "", 0))
        if kind == tarfile.SYMTYPE:
            seen = resolve_link(seen, linkname, dirs)
            if seen is None:
                raise SystemExit(f"FAIL: bin {name!r} ({path}) has a link that does not resolve inside the archive ({linkname})")
        elif kind == tarfile.LNKTYPE:
            seen = linkname
        elif kind in (tarfile.REGTYPE, tarfile.AREGTYPE):
            if not mode & 0o111:
                raise SystemExit(f"FAIL: bin {name!r} ({path}) ends at {seen}, which is not executable")
            return
        else:
            raise SystemExit(f"FAIL: bin {name!r} ({path}) does not resolve to a file inside the archive (stopped at {seen})")
    raise SystemExit(f"FAIL: bin {name!r} ({path}) is a link loop")


def main() -> None:
    platform, archive, manifest = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])
    # Provenance fields below describe the current recipe; only pack.sh, which has
    # verified the prefix's build record, may vouch for them. VERIFY_ONLY skips them.
    recipe_sha256 = os.environ.get("RECIPE_SHA256", "")
    if not recipe_sha256 and not os.environ.get("VERIFY_ONLY"):
        raise SystemExit("FAIL: RECIPE_SHA256 is unset; run pack.sh (or set VERIFY_ONLY=1 to check only)")
    pins = tomllib.loads((here / "pins.toml").read_text())
    stem = f"{pins['tool']['name']}-{pins['source']['commit'][:8]}-{platform}"
    if archive.name != f"{stem}.tar.zst":
        raise SystemExit(f"FAIL: archive must be named {stem}.tar.zst, got {archive.name}")

    files, tops, entries, dirs = [], set(), {}, set()
    zstd = subprocess.Popen(["zstd", "-dc", str(archive)], stdout=subprocess.PIPE)
    with tarfile.open(fileobj=zstd.stdout, mode="r|") as tar:
        for m in tar:
            parts = m.name.split("/")
            if m.name.startswith("/") or ".." in parts:
                raise SystemExit(f"FAIL: archive member {m.name!r} is absolute or contains ..")
            tops.add(parts[0])
            parent = posixpath.dirname(m.name.rstrip("/"))
            while parent:
                dirs.add(parent)
                parent = posixpath.dirname(parent)
            if m.isfile() or m.issym() or m.islnk():
                files.append(m.name)
                entries[m.name] = (m.type, m.linkname, m.mode)
        while zstd.stdout.read(1 << 20):  # tar stops at its end marker; zstd may still be writing padding
            pass
    if zstd.wait() != 0:
        raise SystemExit("FAIL: zstd could not decompress the archive")
    if tops != {stem}:
        raise SystemExit(f"FAIL: top-level entries must be exactly {stem}, got {sorted(tops)}")
    bins = resolve_bins(files, pins["tool"]["bin"])
    for name, path in bins.items():
        check_runnable(name, path, entries, dirs)

    if not recipe_sha256:
        print(f"verified: {len(bins)} bin names resolve uniquely (no manifest written)")
        return

    patches = {}
    for p in sorted((here / "patches").glob("*/*.patch")):
        if p.parent.name in ("common", platform.split("-")[0]):
            patches[f"{p.parent.name}/{p.name}"] = sha256_of(p)

    result = {
        "name": pins["tool"]["name"],
        "version": pins["tool"]["version"],
        "platform": platform,
        "source": pins["source"],
        "iwyu": pins["iwyu"],
        "patches": patches,
        # Fingerprint of pins, build scripts, Dockerfile and patches; identical for the
        # two Linux platforms of one recipe revision, different on darwin.
        "recipe_sha256": recipe_sha256,
        "archive": {
            "file": archive.name,
            "sha256": sha256_of(archive),
            "size_bytes": archive.stat().st_size,
            "top_level_dir": f"{stem}/",
            "compression": "zstd -19",
        },
        "bin": {name: path.removeprefix(f"{stem}/") for name, path in bins.items()},
    }
    manifest.write_text(json.dumps(result, indent=2) + "\n")
    print(f"manifest: {manifest} ({len(bins)} bin names resolve uniquely)")


main()

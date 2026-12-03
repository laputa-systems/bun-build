"""Commit-verified shallow acquisition of the pinned WebKit source."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
from pathlib import Path

from buildsys.toolchain import ToolchainError, _run, owned_tool_bin

WEBKIT_REPOSITORY = "https://github.com/oven-sh/WebKit.git"


class WebKitError(Exception):
    pass


def _git(git: Path, cwd: Path, *args: str) -> str:
    try:
        return _run([str(git), *args], cwd=cwd).stdout.strip()
    except ToolchainError as error:
        raise WebKitError(str(error)) from error


def webkit_revision(root: Path) -> str:
    try:
        bootstrap = json.loads((root / "bootstrap.lock.json").read_text(encoding="utf-8"))
        revision = bootstrap["upstream"]["webkit_revision"]
    except (OSError, KeyError, TypeError, json.JSONDecodeError) as error:
        raise WebKitError(f"cannot read pinned WebKit revision: {error}") from error
    if not isinstance(revision, str) or len(revision) != 40 or any(char not in "0123456789abcdef" for char in revision):
        raise WebKitError(f"invalid pinned WebKit revision: {revision!r}")
    return revision


def _valid_checkout(git: Path, path: Path, revision: str) -> bool:
    marker = path / ".git" / "buildsys-webkit"
    if not marker.is_file() or marker.read_text(encoding="utf-8").strip() != revision:
        return False
    try:
        head = _git(git, path, "rev-parse", "HEAD")
        object_name = _git(git, path, "rev-parse", f"{revision}^{{commit}}")
        _git(git, path, "diff-index", "--quiet", "HEAD", "--")
    except WebKitError:
        return False
    return head == revision and object_name == revision


def _fetch_into(git: Path, path: Path, revision: str) -> None:
    path.mkdir(parents=True)
    _git(git, path, "init", "-q")
    _git(git, path, "remote", "add", "origin", WEBKIT_REPOSITORY)
    tag = f"refs/tags/autobuild-{revision}"
    fetch = subprocess.run(
        [str(git), "fetch", "--depth=1", "--no-tags", "origin", tag],
        cwd=path,
        text=True,
        capture_output=True,
        check=False,
    )
    if fetch.returncode != 0:
        try:
            _git(git, path, "fetch", "--depth=1", "--no-tags", "origin", revision)
        except WebKitError as error:
            raise WebKitError(
                f"cannot shallow-fetch pinned WebKit commit {revision} by tag {tag!r} or commit:\n{fetch.stderr}{error}"
            ) from error
    object_name = _git(git, path, "rev-parse", "FETCH_HEAD^{commit}")
    if object_name != revision:
        raise WebKitError(f"shallow WebKit fetch verified {object_name}, not pinned {revision}")
    _git(git, path, "checkout", "-q", "--detach", revision)
    (path / ".git" / "buildsys-webkit").write_text(revision + "\n", encoding="utf-8")


def prepare_webkit(root: Path, triple: str) -> Path:
    """Return a pristine shallow checkout whose HEAD is exactly the locked commit."""
    revision = webkit_revision(root)
    git = owned_tool_bin(root, "git", triple) / "git"
    if not git.is_file():
        raise WebKitError(f"owned git executable is missing: {git}")
    parent = root / ".work" / "src"
    destination = parent / f"webkit-{revision}"
    if destination.exists():
        if _valid_checkout(git, destination, revision):
            return destination
        raise WebKitError(
            f"existing WebKit checkout is not pristine at the pinned commit; refusing to overwrite it: {destination}"
        )
    parent.mkdir(parents=True, exist_ok=True)
    temporary = parent / f".webkit-{revision}.{os.getpid()}.tmp"
    shutil.rmtree(temporary, ignore_errors=True)
    try:
        _fetch_into(git, temporary, revision)
        os.replace(temporary, destination)
    except (OSError, WebKitError):
        shutil.rmtree(temporary, ignore_errors=True)
        raise
    return destination

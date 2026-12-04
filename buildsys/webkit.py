"""Commit-verified shallow acquisition of the pinned WebKit source."""

from __future__ import annotations

import json
import os
import tempfile
from pathlib import Path

from buildsys.toolchain import ToolchainError, _run, owned_tool_bin

WEBKIT_REPOSITORY = "https://github.com/oven-sh/WebKit.git"


class WebKitError(Exception):
    pass


def _git(git: Path, cwd: Path, *args: str, env: dict[str, str]) -> str:
    try:
        return _run([str(git), *args], cwd=cwd, env=env).stdout.strip()
    except ToolchainError as error:
        raise WebKitError(str(error)) from error


def _git_environment(git: Path) -> dict[str, str]:
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    env.update({
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_TERMINAL_PROMPT": "0",
        "PATH": os.pathsep.join([str(git.parent), env.get("PATH", os.defpath)]),
    })
    return env


def _https_helper(git: Path, cwd: Path, env: dict[str, str]) -> Path:
    for directory in dict.fromkeys(os.get_exec_path(env)):
        candidate = (Path(directory) / "git").absolute()
        if not candidate.is_file() or not os.access(candidate, os.X_OK):
            continue
        try:
            exec_path = Path(_git(candidate, cwd, "--exec-path", env=env))
        except WebKitError:
            continue
        helper = exec_path / "git-remote-https"
        if helper.is_absolute() and helper.is_file() and os.access(helper, os.X_OK):
            return helper
    raise WebKitError(
        f"HTTPS transport is unavailable for {WEBKIT_REPOSITORY}. "
        f"Install a host Git with git-remote-https on PATH to accompany {git}."
    )


def webkit_revision(root: Path) -> str:
    try:
        bootstrap = json.loads((root / "bootstrap.lock.json").read_text(encoding="utf-8"))
        revision = bootstrap["upstream"]["webkit_revision"]
    except (OSError, KeyError, TypeError, json.JSONDecodeError) as error:
        raise WebKitError(f"cannot read pinned WebKit revision: {error}") from error
    if not isinstance(revision, str) or len(revision) != 40 or any(char not in "0123456789abcdef" for char in revision):
        raise WebKitError(f"invalid pinned WebKit revision: {revision!r}")
    return revision


def _valid_checkout(git: Path, path: Path, revision: str, env: dict[str, str]) -> bool:
    marker = path / ".git" / "buildsys-webkit"
    if not marker.is_file() or marker.read_text(encoding="utf-8").strip() != revision:
        return False
    try:
        head = _git(git, path, "rev-parse", "HEAD", env=env)
        object_name = _git(git, path, "rev-parse", f"{revision}^{{commit}}", env=env)
        tracked_changes = _git(git, path, "status", "--porcelain=v1", "--untracked-files=no", env=env)
    except WebKitError:
        return False
    return head == revision and object_name == revision and tracked_changes == ""


def _fetch_into(git: Path, path: Path, revision: str, env: dict[str, str]) -> None:
    path.mkdir()
    _git(git, path, "init", "-q", "--object-format=sha1", env=env)
    _git(git, path, "remote", "add", "origin", WEBKIT_REPOSITORY, env=env)
    tag = f"refs/tags/autobuild-{revision}"
    with tempfile.TemporaryDirectory(dir=path / ".git", prefix="https-") as raw_exec_path:
        exec_path = Path(raw_exec_path)
        (exec_path / "git-remote-https").symlink_to(_https_helper(git, path, env))
        fetch_env = {**env, "GIT_EXEC_PATH": str(exec_path), "GIT_ALLOW_PROTOCOL": "https"}
        fetch = ("fetch", "--depth=1", "--no-tags", "origin")
        try:
            _git(git, path, *fetch, tag, env=fetch_env)
        except WebKitError as tag_error:
            try:
                _git(git, path, *fetch, revision, env=fetch_env)
            except WebKitError as error:
                raise WebKitError(
                    f"cannot shallow-fetch pinned WebKit commit {revision} by tag {tag!r} or commit:\n{tag_error}\n{error}"
                ) from error
    object_name = _git(git, path, "rev-parse", "FETCH_HEAD^{commit}", env=env)
    if object_name != revision:
        raise WebKitError(f"shallow WebKit fetch verified {object_name}, not pinned {revision}")
    _git(git, path, "checkout", "-q", "--detach", revision, env=env)
    (path / ".git" / "buildsys-webkit").write_text(revision + "\n", encoding="utf-8")


def prepare_webkit(root: Path, triple: str) -> Path:
    """Return a pristine shallow checkout whose HEAD is exactly the locked commit."""
    revision = webkit_revision(root)
    git = owned_tool_bin(root, "git", triple) / "git"
    if not git.is_file():
        raise WebKitError(f"owned git executable is missing: {git}")
    env = _git_environment(git)
    parent = root / ".work" / "src"
    destination = parent / f"webkit-{revision}"
    if destination.exists():
        if _valid_checkout(git, destination, revision, env):
            return destination
        raise WebKitError(
            f"existing WebKit checkout is not pristine at the pinned commit; refusing to overwrite it: {destination}"
        )
    parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=parent, prefix=f".webkit-{revision}.") as raw_temporary:
        temporary = Path(raw_temporary) / "checkout"
        _fetch_into(git, temporary, revision, env)
        try:
            os.replace(temporary, destination)
        except OSError:
            if not _valid_checkout(git, destination, revision, env):
                raise
    return destination

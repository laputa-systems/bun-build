from __future__ import annotations

import json
from pathlib import Path

from buildlib import release

PRODUCT = "bun"
INSTALL_DIRNAME = "bun"
RELEASE_DIRNAME = "release"


class ProductError(Exception):
    pass


def upstream_facts(root: Path) -> dict[str, str]:
    try:
        upstream = json.loads((root / "bootstrap.lock.json").read_text(encoding="utf-8"))["upstream"]
        revision = upstream["revision"]
        version = upstream["distribution_version"]
        webkit = upstream["webkit_revision"]
    except (OSError, KeyError, TypeError, json.JSONDecodeError) as error:
        raise ProductError(f"cannot read upstream product identity: {error}") from error
    if not isinstance(revision, str) or len(revision) != 40:
        raise ProductError(f"invalid upstream Bun revision: {revision!r}")
    if not isinstance(version, str) or not version:
        raise ProductError(f"invalid upstream Bun distribution version: {version!r}")
    if not isinstance(webkit, str) or len(webkit) != 40:
        raise ProductError(f"invalid upstream WebKit revision: {webkit!r}")
    return {"revision": revision, "version": version, "webkit_revision": webkit}


def archive_name(version: str, triple: str) -> str:
    return release.archive_name(PRODUCT, version, triple)


def manifest_name(version: str, triple: str) -> str:
    return release.manifest_name(PRODUCT, version, triple)

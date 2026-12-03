from __future__ import annotations

import json
import os
import shutil
import tarfile
from pathlib import Path

from buildlib import hashing

from buildsys import product, qualify


class VerifyError(Exception):
    pass


def _safe_extract(archive: Path, destination: Path) -> None:
    if destination.exists():
        if not destination.is_dir() or destination.is_symlink():
            raise VerifyError(f"refusing to replace non-directory verification tree: {destination}")
        shutil.rmtree(destination)
    destination.mkdir(parents=True)
    with tarfile.open(archive, "r:xz") as bundle:
        for member in bundle.getmembers():
            name = member.name
            if name.startswith("/") or ".." in Path(name).parts:
                raise VerifyError(f"unsafe archive member: {name}")
        bundle.extractall(destination, filter="data")


def verify(root: Path, triple: str) -> dict[str, object]:
    facts = product.upstream_facts(root)
    dist = root / "dist" / triple
    archive = dist / product.archive_name(facts["version"], triple)
    manifest_path = dist / product.manifest_name(facts["version"], triple)
    if not archive.is_file():
        raise VerifyError(f"missing packaged archive; run package first: {archive}")
    if not manifest_path.is_file():
        raise VerifyError(f"missing package manifest; run package first: {manifest_path}")
    try:
        manifest: object = json.loads(manifest_path.read_text(encoding="utf-8"))
    except ValueError as error:
        raise VerifyError(f"invalid package manifest {manifest_path}: {error}") from error
    if not isinstance(manifest, dict):
        raise VerifyError(f"invalid package manifest {manifest_path}: expected an object")
    target = manifest.get("target")
    if not isinstance(target, str):
        raise VerifyError(f"invalid package manifest {manifest_path}: target is not a string")
    archive_sha256 = hashing.sha256_file(archive)
    if manifest.get("sha256") != archive_sha256:
        raise VerifyError("packaged archive no longer matches its manifest SHA-256")
    if manifest.get("size") != archive.stat().st_size:
        raise VerifyError("packaged archive no longer matches its manifest size")
    if target != triple:
        raise VerifyError(f"package manifest is not for target {triple}")
    if manifest.get("source_revision") != facts["revision"]:
        raise VerifyError("package manifest does not name the pinned upstream Bun revision")

    verification_root = root / ".work" / "verify" / triple
    extraction = verification_root / "extracted"
    _safe_extract(archive, extraction)
    executable = extraction / product.INSTALL_DIRNAME / "bin" / "bun"
    if not executable.is_file() or not os.access(executable, os.X_OK):
        raise VerifyError(f"archive extraction did not produce an executable bun: {executable}")

    upstream_version = facts["version"].split("-dev.", 1)[0]
    try:
        qualification = qualify.qualify(
            root,
            triple,
            executable,
            verification_root / "qualification",
            upstream_version=upstream_version,
            revision=facts["revision"],
        )
    except qualify.QualificationError as error:
        raise VerifyError(f"packaged Bun verification failed: {error}") from error
    record = {
        "archive": str(archive),
        "sha256": archive_sha256,
        "target": triple,
        "qualification": qualification,
    }
    record_path = verification_root / "verify-record.json"
    record_path.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return record

from __future__ import annotations

import shutil
from collections.abc import Iterable
from pathlib import Path

from buildlib import locks, tools

from buildsys.architecture import validate_input_architecture
from buildsys.lockmodel import (
    input_filename,
    validate_input_contract,
    write_json_atomic,
)


class FetchInputsError(Exception):
    pass


def downloads_dir(root: Path) -> Path:
    return root / ".work" / "downloads"


def ready_path(root: Path, triple: str) -> Path:
    return root / ".work" / "inputs" / triple / "ready.json"


def destination_for(root: Path, item: locks.Input) -> Path:
    return downloads_dir(root) / item.sha256 / input_filename(item.url)


def applicable_inputs(items: Iterable[locks.Input], triple: str) -> list[locks.Input]:
    return [item for item in items if item.target in (None, triple) and item.role not in {"build-tool", "reference"}]


def fetch_input_files(root: Path, items: Iterable[locks.Input]) -> list[dict[str, object]]:
    records: list[dict[str, object]] = []
    for item in items:
        validate_input_contract(item)
        destination = destination_for(root, item)
        try:
            locks.fetch_input(item, destination)
        except locks.FetchError as error:
            raise FetchInputsError(str(error)) from error
        validate_input_architecture(item, destination)
        records.append({
            "name": item.name,
            "path": str(destination.relative_to(root)),
            "sha256": item.sha256,
            "size": item.size,
            "role": item.role,
            "target": item.target,
        })
    return records


def install_owned_tools(root: Path, triple: str) -> list[dict[str, object]]:
    lock_path = root / ".github" / "tools.lock.json"
    lock = tools.load_lock(lock_path)
    records: list[dict[str, object]] = []
    for tool in sorted(lock.entries):
        entry = lock.entry(tool)
        pin = entry.asset_for(triple)
        try:
            bin_dir = tools.install(lock, tool, root / ".work" / "tools", target=triple)
        except (locks.FetchError, tools.ToolError, OSError, shutil.Error) as error:
            raise FetchInputsError(f"{tool}: {error}") from error
        records.append({
            "tool": tool,
            "path": str(bin_dir.relative_to(root)),
            "sha256": pin.sha256,
            "size": pin.size,
            "tag": entry.tag,
        })
    return records


def fetch_input_set(
    root: Path,
    triple: str,
    items: Iterable[locks.Input],
    *,
    install_tools: bool = False,
) -> dict[str, object]:
    records = fetch_input_files(root, items)
    tool_records = install_owned_tools(root, triple) if install_tools else []
    ready: dict[str, object] = {
        "schema_version": 1,
        "target": triple,
        "inputs": records,
        "tools": tool_records,
    }
    write_json_atomic(ready_path(root, triple), ready)
    return ready


def fetch_target(root: Path, triple: str) -> dict[str, object]:
    lock = locks.load_sources(root / "sources.lock.json")
    return fetch_input_set(root, triple, applicable_inputs(lock.inputs, triple), install_tools=True)

from __future__ import annotations

import tempfile
import unittest
from pathlib import Path
from typing import cast

from buildsys.inventory import (
    CARGO_EXPECTATIONS,
    NATIVE_DEPENDENCIES,
    PACKAGE_LOCK_EXPECTATIONS,
    InventoryError,
    inspect_source,
)

REPO_ROOT = Path(__file__).resolve().parents[1]


def scratch(test: unittest.TestCase) -> Path:
    root = REPO_ROOT / ".work" / "tmp"
    root.mkdir(parents=True, exist_ok=True)
    temporary = tempfile.TemporaryDirectory(dir=root)
    test.addCleanup(temporary.cleanup)
    return Path(temporary.name)


def write_jsonc(path: Path, entries: int, unpinned: int = 0) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    rows = []
    for index in range(entries):
        integrity = "" if index < unpinned else "sha512-test"
        name = "bun-types" if index == 0 and unpinned else f"pkg-{index}"
        rows.append(f'"{name}": ["{name}@1.0.0", "", {{}}, "{integrity}"]')
    packages = ",\n".join(rows)
    path.write_text('{"lockfileVersion": 1, "packages": {\n' + packages + ",\n}}\n", encoding="utf-8")


def fixture(root: Path) -> Path:
    source = root / "bun"
    source.mkdir()
    (source / "Cargo.toml").write_text(
        '[workspace.dependencies]\nrust-argon2 = { path = "vendor/rust-argon2" }\nlol_html = { path = "vendor/lolhtml" }\n',
        encoding="utf-8",
    )
    sqlite = source / "src" / "jsc" / "bindings" / "sqlite" / "sqlite3.c"
    sqlite.parent.mkdir(parents=True)
    sqlite.write_text("int sqlite3_main;\n", encoding="utf-8")
    (source / "scripts" / "build" / "deps").mkdir(parents=True)
    (source / "scripts" / "build" / "configure.ts").write_text('findSystemTool("perl")\n', encoding="utf-8")
    (source / "scripts" / "build" / "deps" / "webkit.ts").write_text(
        "perl perl ruby ruby ruby ruby ruby python python python python python python python python python python\n",
        encoding="utf-8",
    )
    for dep in NATIVE_DEPENDENCIES:
        script = source / "scripts" / "build" / "deps" / f"{dep.name}.ts"
        script.write_text(dep.repository + "\n" + dep.commit + "\n" + "\n".join(dep.patches), encoding="utf-8")
        for patch in dep.patches:
            path = source / patch
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("patch\n", encoding="utf-8")
    lock_lines = ["version = 3"]
    for index in range(CARGO_EXPECTATIONS["registry"]):
        lock_lines.extend((
            "[[package]]",
            f'name = "registry-{index}"',
            'version = "1.0.0"',
            'source = "registry+https://github.com/rust-lang/crates.io-index"',
            f'checksum = "{index:064x}"',
        ))
    for index in range(CARGO_EXPECTATIONS["path"]):
        lock_lines.extend(("[[package]]", f'name = "path-{index}"', 'version = "0.0.0"'))
    (source / "Cargo.lock").write_text("\n".join(lock_lines) + "\n", encoding="utf-8")
    for relative, expected in PACKAGE_LOCK_EXPECTATIONS.items():
        write_jsonc(source / relative, cast(int, expected["entries"]), len(cast(list[str], expected["unpinned_workspace_entries"])))
    return source


class InventoryTest(unittest.TestCase):
    def test_source_inventory_counts_and_tools(self):
        source = fixture(scratch(self))
        document = inspect_source(source)
        self.assertEqual(len(document["native_dependencies"]), 8)
        self.assertEqual(document["cargo"]["registry"], 179)
        self.assertEqual(document["cargo"]["git"], 0)
        self.assertEqual(document["cargo"]["path"], 147)
        self.assertEqual([item["integrity"] for item in document["bun_packages"]], [42, 1, 111])
        self.assertEqual(document["webkit_icu"]["version"], "79.1")
        self.assertIn("ruby", [item["name"] for item in document["host_contract_tools"]])

    def test_git_cargo_dependency_fails_inventory(self):
        source = fixture(scratch(self))
        lock = (source / "Cargo.lock").read_text(encoding="utf-8")
        (source / "Cargo.lock").write_text(lock.replace('source = "registry+https://github.com/rust-lang/crates.io-index"', 'source = "git+https://example.invalid/x"', 1), encoding="utf-8")
        with self.assertRaises(InventoryError):
            inspect_source(source)


if __name__ == "__main__":
    unittest.main()

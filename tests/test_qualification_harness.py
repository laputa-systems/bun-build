"""B5 harness: wrong identity, changed bytes, missing capabilities and cache mismatches fail."""

from __future__ import annotations

import subprocess
import tempfile
import unittest
import unittest.mock
from pathlib import Path

from buildsys import bunbuild, cachecheck, qualify

REPO_ROOT = Path(__file__).resolve().parents[1]
REVISION = "eb788fcfeac80f6e701a25086672237775e02fe3"
TRIPLE = "x86_64-unknown-linux-musl"

FAKE_BUN = """#!/bin/sh
case "$1" in
  --version) echo 1.4.6 ;;
  --revision) echo "${FAKE_REVISION:-1.4.6+eb788fcfe}" ;;
  sqlite.ts) echo "error: Cannot find module bun:sqlite" >&2; exit 1 ;;
  install) [ "$2" = --frozen-lockfile ] && exit "${FAKE_FROZEN_EXIT:-1}"; exit 0 ;;
  *) echo "${FAKE_STDOUT:-}" ;;
esac
"""


def completed(exit_code: int, stdout: str = "") -> subprocess.CompletedProcess[str]:
    return subprocess.CompletedProcess([], exit_code, stdout, "")


class FunctionalHarnessTest(unittest.TestCase):
    def scratch(self) -> Path:
        root = REPO_ROOT / ".work" / "tmp"
        root.mkdir(parents=True, exist_ok=True)
        temporary = tempfile.TemporaryDirectory(dir=root)
        self.addCleanup(temporary.cleanup)
        return Path(temporary.name)

    def fake_bun(self, directory: Path) -> Path:
        executable = directory / "bun"
        executable.write_text(FAKE_BUN, encoding="utf-8")
        executable.chmod(0o755)
        return executable

    def run_checks(self, names: set[str], env: dict[str, str]) -> list[str]:
        work = self.scratch()
        executable = self.fake_bun(work)
        fixtures = qualify.prepare_workspace(work / "qualify")
        (fixtures / "app" / "bun.lock").write_text("{}\n", encoding="utf-8")
        checks = tuple(check for check in qualify.functional_checks("1.4.6", REVISION) if check.name in names)
        _, failures = qualify.run_functional(executable, checks, fixtures, {"PATH": "/usr/bin:/bin", **env})
        return failures

    def test_a_wrong_source_revision_fails(self):
        failures = self.run_checks({"version", "revision"}, {"FAKE_REVISION": "1.4.6+0123456789"})
        self.assertEqual(len(failures), 1)
        self.assertIn("revision", failures[0])

    def test_a_missing_capability_fails(self):
        failures = self.run_checks({"sqlite"}, {})
        self.assertEqual(len(failures), 1)
        self.assertIn("sqlite: expected to succeed", failures[0])

    def test_a_frozen_lockfile_that_installs_anyway_fails(self):
        self.assertEqual(self.run_checks({"frozen-lockfile"}, {}), [])
        failures = self.run_checks({"frozen-lockfile"}, {"FAKE_FROZEN_EXIT": "0"})
        self.assertIn("frozen-lockfile: expected to fail", failures[0])

    def test_output_must_contain_the_expected_line(self):
        check = qualify.Check("http", ("{bun}", "http.ts"), "http ok")
        self.assertIsNone(qualify.check_failure(check, completed(0, "noise\nhttp ok\n")))
        self.assertIn("lacks 'http ok'", str(qualify.check_failure(check, completed(0, "http okay\n"))))


class BinaryHarnessTest(unittest.TestCase):
    def test_needed_libraries_are_read_from_readobj_output(self):
        output = "File: bun\nFormat: elf64-x86-64\nNeededLibraries [\n  libc.so\n  libstdc++.so.6\n]\n"
        self.assertEqual(qualify.needed_libraries(output), ["libc.so", "libstdc++.so.6"])

    def test_wrong_interpreter_foreign_runtime_and_leaked_paths_fail(self):
        good = {"interpreter": "/lib/ld-musl-x86_64.so.1", "needed": ["libc.so"], "leaked_paths": []}
        self.assertEqual(qualify.binary_failures(TRIPLE, good), [])
        bad = {"interpreter": "/lib64/ld-linux-x86-64.so.2", "needed": ["libc.so", "libgcc_s.so.1"], "leaked_paths": ["/home/builder"]}
        failures = qualify.binary_failures(TRIPLE, bad)
        self.assertEqual(len(failures), 3)


class CacheMismatchHarnessTest(unittest.TestCase):
    def test_an_unexplained_cache_mismatch_fails(self):
        with tempfile.TemporaryDirectory(dir=REPO_ROOT / ".work" / "tmp") as raw:
            root = Path(raw)
            source = root / "source"
            build_dir = source / "build" / "release-local"
            kache = root / "kache"
            prepared = {"language": {"source": source}, "build_dir": build_dir, "kache": kache}
            outputs = iter([b"reference", b"cold", b"warm"])

            def fake_build(_root: Path, _triple: str, _jobs: int, _cache: bunbuild.CacheMode) -> dict[str, object]:
                (build_dir / "obj").mkdir(parents=True, exist_ok=True)
                (build_dir / "obj" / "a.o").write_bytes(next(outputs))
                return {}

            with (
                unittest.mock.patch.object(bunbuild, "prepare_build", return_value=prepared),
                unittest.mock.patch.object(bunbuild, "build", side_effect=fake_build),
                self.assertRaisesRegex(cachecheck.CacheCheckError, "cold: different obj/a.o"),
            ):
                cachecheck.cache_equivalence(root, TRIPLE, 1)
            self.assertTrue((root / ".work" / "cache-equivalence" / TRIPLE / "report.json").is_file())


if __name__ == "__main__":
    unittest.main()

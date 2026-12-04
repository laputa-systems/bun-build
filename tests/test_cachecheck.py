from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

from buildsys import bunbuild, cachecheck

TRIPLE = "x86_64-unknown-linux-musl"


class ArtifactDigestTest(unittest.TestCase):
    def test_digests_compiled_artifacts_and_top_level_executables_only(self):
        with tempfile.TemporaryDirectory() as raw:
            build = Path(raw)
            (build / "obj" / "src").mkdir(parents=True)
            (build / "obj" / "src" / "a.cpp.o").write_bytes(b"object")
            (build / "rust-target" / "deps").mkdir(parents=True)
            (build / "rust-target" / "deps" / "libx.rlib").write_bytes(b"rlib")
            (build / "libdep.a").write_bytes(b"archive")
            (build / "bun").write_bytes(b"exe")
            (build / "bun").chmod(0o755)
            (build / "build.ninja").write_text("rule x\n")
            (build / "codegen").mkdir()
            (build / "codegen" / "tool").write_bytes(b"nested executable")
            (build / "codegen" / "tool").chmod(0o755)
            digests = cachecheck.artifact_digests(build)
        self.assertEqual(sorted(digests), ["bun", "libdep.a", "obj/src/a.cpp.o", "rust-target/deps/libx.rlib"])

    def test_comparison_reports_missing_unexpected_and_different_artifacts(self):
        reference = {"a.o": "1", "b.o": "2", "c.o": "3"}
        candidate = {"a.o": "1", "b.o": "changed", "d.o": "4"}
        self.assertEqual(
            cachecheck.compare_artifacts(reference, candidate),
            {"missing": ["c.o"], "unexpected": ["d.o"], "different": ["b.o"]},
        )


class EventSummaryTest(unittest.TestCase):
    def events(self, *rows: dict[str, object]) -> list[dict[str, object]]:
        return list(rows)

    def test_summary_splits_languages_and_counts_passthrough_reasons(self):
        summary = cachecheck.summarize_events(self.events(
            {"result": "miss", "object_output": "a.o"},
            {"result": "passthrough", "object_output": "b.o", "passthrough_reason": "unsupported|flag"},
            {"result": "local_hit", "crate_name": "x"},
        ))
        self.assertEqual(summary["results"], {"cc": {"miss": 1, "passthrough": 1}, "rust": {"local_hit": 1}})
        self.assertEqual(summary["passthrough_reasons"], {"cc: unsupported|flag": 1})

    def test_warm_build_requires_restores_and_no_recompiles_per_language(self):
        restored = cachecheck.summarize_events(self.events(
            {"result": "local_hit", "object_output": "a.o"},
            {"result": "local_hit", "crate_name": "x"},
        ))
        self.assertEqual(cachecheck.require_warm_restores(restored), [])
        recompiled = cachecheck.summarize_events(self.events(
            {"result": "local_hit", "object_output": "a.o"},
            {"result": "miss", "object_output": "b.o"},
        ))
        self.assertEqual(
            cachecheck.require_warm_restores(recompiled),
            ["warm build recompiled 1 cc jobs", "warm build restored no rust job"],
        )

    def test_events_are_read_after_the_recorded_offset(self):
        with tempfile.TemporaryDirectory() as raw:
            runtime = Path(raw)
            log = runtime / "events.jsonl"
            log.write_text(json.dumps({"result": "miss"}) + "\n")
            offset = log.stat().st_size
            with log.open("a") as stream:
                stream.write(json.dumps({"result": "local_hit"}) + "\n")
            self.assertEqual(cachecheck.read_events(runtime, after=offset), [{"result": "local_hit"}])


class CacheModeTest(unittest.TestCase):
    def test_unknown_mode_is_rejected_with_the_choices(self):
        self.assertIs(bunbuild.cache_mode("kache"), bunbuild.CacheMode.KACHE)
        with self.assertRaisesRegex(bunbuild.BunBuildError, "expected one of: off, kache"):
            bunbuild.cache_mode("ccache")

    def test_kache_environment_is_hermetic_and_fits_the_socket_limit(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            kache = root / "kache"
            env = bunbuild.kache_environment(root, TRIPLE, kache)
            self.assertEqual(env["BUN_BUILD_COMPILER_LAUNCHER"], str(kache))
            self.assertEqual(env["BUN_BUILD_RUSTC_WRAPPER"], str(kache))
            self.assertEqual(Path(env["KACHE_CONFIG"]).read_text(), "")
            self.assertEqual(env["KACHE_CONFIG"], env["KACHE_HOST_CONFIG"])
            self.assertTrue(Path(env["KACHE_CACHE_DIR"]).is_relative_to(root / ".work"))
            runtime = Path(env["KACHE_RUNTIME_DIR"])
            self.assertTrue(runtime.is_dir())
            self.assertLess(len(str(runtime.relative_to(root))), 20)


if __name__ == "__main__":
    unittest.main()

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from buildlib import targets as shared_targets

from buildsys import toolchain

REPO_ROOT = Path(__file__).resolve().parents[1]


def scratch(test: unittest.TestCase) -> Path:
    root = REPO_ROOT / ".work" / "tmp"
    root.mkdir(parents=True, exist_ok=True)
    temporary = tempfile.TemporaryDirectory(dir=root)
    test.addCleanup(temporary.cleanup)
    return Path(temporary.name)


def run_ninja(executable: Path, cwd: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run([str(executable), *args], cwd=cwd, text=True, capture_output=True, check=False)


def command_lines(stdout: str) -> list[str]:
    lines = []
    for line in stdout.splitlines():
        if line.startswith("[") and "] " in line:
            lines.append(line.split("] ", 1)[1])
        else:
            lines.append(line)
    return lines


def write_validation_fixture(directory: Path, validation_command: str) -> None:
    directory.mkdir(parents=True)
    (directory / "build.ninja").write_text(
        "rule make\n"
        "  command = printf artifact > artifact && printf x >> artifact.count\n"
        "rule check\n"
        f"  command = {validation_command}\n"
        "build artifact: make seed |@ artifact.validate\n"
        "build artifact.validate: check artifact\n",
        encoding="utf-8",
    )
    (directory / "seed").write_text("seed", encoding="utf-8")


def write_regeneration_fixture(directory: Path) -> None:
    directory.mkdir(parents=True)
    manifest = (
        "rule regen\n"
        "  command = cp build.ninja.in build.ninja\n"
        "rule copy\n"
        "  command = cp seed out\n"
        "build build.ninja: regen build.ninja.in\n"
        "build out: copy seed\n"
        "default out\n"
    )
    (directory / "build.ninja.in").write_text(manifest, encoding="utf-8")
    (directory / "build.ninja").write_text(manifest, encoding="utf-8")
    (directory / "seed").write_text("seed", encoding="utf-8")
    os.utime(directory / "build.ninja", (1_000_000, 1_000_000))
    os.utime(directory / "build.ninja.in", (2_000_000, 2_000_000))


class NinjaParityTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        try:
            cls.triple = os.environ.get("TARGET") or shared_targets.native_target().triple
        except shared_targets.UnsupportedTargetError as error:
            raise unittest.SkipTest(str(error)) from error
        cls.gluon = toolchain.owned_tool_bin(REPO_ROOT, "gluon", cls.triple) / "ninja"
        cls.oracle = toolchain.prepare_ninja(REPO_ROOT, cls.triple, toolchain._input_paths(REPO_ROOT, cls.triple))

    def assert_validation_parity(self, oracle_dir: Path, gluon_dir: Path) -> None:
        first_oracle = run_ninja(self.oracle, oracle_dir, "artifact")
        first_gluon = run_ninja(self.gluon, gluon_dir, "artifact")
        self.assertEqual(first_oracle.returncode, 0, first_oracle.stderr + first_oracle.stdout)
        self.assertEqual(first_gluon.returncode, first_oracle.returncode, first_gluon.stderr + first_gluon.stdout)
        self.assertEqual(command_lines(first_gluon.stdout), command_lines(first_oracle.stdout))
        for directory in (oracle_dir, gluon_dir):
            self.assertEqual((directory / "artifact").read_text(), "artifact")
            self.assertEqual((directory / "artifact.validate").read_text(), "checked")
            self.assertEqual((directory / "artifact.count").read_text(), "x")
        second_oracle = run_ninja(self.oracle, oracle_dir, "artifact")
        second_gluon = run_ninja(self.gluon, gluon_dir, "artifact")
        self.assertIn("no work to do", second_oracle.stdout)
        self.assertEqual(second_gluon.returncode, second_oracle.returncode)
        self.assertEqual(second_gluon.stdout, second_oracle.stdout)
        for directory in (oracle_dir, gluon_dir):
            (directory / "artifact.validate").unlink()
        third_oracle = run_ninja(self.oracle, oracle_dir, "artifact")
        third_gluon = run_ninja(self.gluon, gluon_dir, "artifact")
        self.assertEqual(third_oracle.returncode, 0, third_oracle.stderr + third_oracle.stdout)
        self.assertEqual(third_gluon.returncode, third_oracle.returncode, third_gluon.stderr + third_gluon.stdout)
        self.assertEqual(command_lines(third_gluon.stdout), command_lines(third_oracle.stdout))
        for directory in (oracle_dir, gluon_dir):
            self.assertEqual((directory / "artifact.validate").read_text(), "checked")
            self.assertEqual((directory / "artifact.count").read_text(), "x")

    def test_validation_that_depends_on_its_product_matches_oracle(self):
        root = scratch(self)
        oracle = root / "oracle"
        gluon = root / "gluon"
        write_validation_fixture(oracle, "test -e artifact && printf checked > artifact.validate")
        shutil.copytree(oracle, gluon, dirs_exist_ok=True)
        self.assert_validation_parity(oracle, gluon)

    def test_validation_failure_matches_oracle(self):
        root = scratch(self)
        results = []
        for name in ("oracle", "gluon"):
            directory = root / name
            write_validation_fixture(directory, "false")
            executable = self.oracle if name == "oracle" else self.gluon
            results.append(run_ninja(executable, directory, "artifact"))
        self.assertNotEqual(results[0].returncode, 0)
        self.assertEqual(results[1].returncode, results[0].returncode)
        for name in ("oracle", "gluon"):
            self.assertEqual((root / name / "artifact").read_text(), "artifact")


    def test_build_rule_may_follow_a_line_continuation_like_oracle(self):
        root = scratch(self)
        results = []
        for name, executable in (("oracle", self.oracle), ("gluon", self.gluon)):
            directory = root / name
            directory.mkdir()
            (directory / "build.ninja").write_text(
                "rule mkdir_stamp\n"
                "  command = mkdir -p $dir && touch $out\n"
                "build obj/.dir: $\n"
                "    mkdir_stamp\n"
                "  dir = obj\n",
                encoding="utf-8",
            )
            result = run_ninja(executable, directory, "obj/.dir")
            results.append((result, directory))
        self.assertEqual(results[0][0].returncode, 0, results[0][0].stderr + results[0][0].stdout)
        self.assertEqual(results[1][0].returncode, results[0][0].returncode, results[1][0].stderr + results[1][0].stdout)
        for _result, directory in results:
            self.assertTrue((directory / "obj").is_dir())
            self.assertTrue((directory / "obj" / ".dir").is_file())

    def test_manifest_regeneration_restat_and_second_noop_match_oracle(self):
        root = scratch(self)
        outputs = []
        for name, executable in (("oracle", self.oracle), ("gluon", self.gluon)):
            directory = root / name
            write_regeneration_fixture(directory)
            first = run_ninja(executable, directory)
            self.assertEqual(first.returncode, 0, first.stderr + first.stdout)
            restat = run_ninja(executable, directory, "-t", "restat", "build.ninja")
            self.assertEqual(restat.returncode, 0, restat.stderr + restat.stdout)
            second = run_ninja(executable, directory)
            outputs.append((first, restat, second, directory))
        self.assertEqual(outputs[0][2].stdout, outputs[1][2].stdout)
        self.assertIn("no work to do", outputs[0][2].stdout)
        for _name, _executable in (("oracle", self.oracle), ("gluon", self.gluon)):
            directory = root / _name
            self.assertEqual((directory / "out").read_text(), "seed")
            self.assertEqual((directory / "build.ninja").read_text(), (directory / "build.ninja.in").read_text())


if __name__ == "__main__":
    unittest.main()

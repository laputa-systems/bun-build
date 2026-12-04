from __future__ import annotations

import os
import shutil
import signal
import subprocess
import tarfile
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


def run_isolated(argv: list[str], cwd: Path) -> subprocess.CompletedProcess[str]:
    process = subprocess.Popen(argv, cwd=cwd, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    try:
        stdout, stderr = process.communicate(timeout=15)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.communicate()
        raise
    return subprocess.CompletedProcess(argv, process.returncode, stdout, stderr)


def command_lines(stdout: str) -> list[str]:
    lines = []
    for line in stdout.splitlines():
        if line.startswith("[") and "] " in line:
            lines.append(line.split("] ", 1)[1])
        else:
            lines.append(line)
    return lines


def make_newer(path: Path, output: Path) -> None:
    timestamp = max(path.stat().st_mtime_ns, output.stat().st_mtime_ns + 1)
    os.utime(path, ns=(timestamp, timestamp))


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


def write_incremental_fixture(directory: Path) -> None:
    directory.mkdir(parents=True)
    (directory / "build.ninja").write_text(
        "rule generate\n"
        "  command = python3 edge.py generate\n"
        "  restat = 1\n"
        "rule compile\n"
        "  command = python3 edge.py compile $out.rsp\n"
        "  rspfile = $out.rsp\n"
        "  rspfile_content = generated.h header.h source.cc\n"
        "  depfile = $out.d\n"
        "  deps = gcc\n"
        "rule finish\n"
        "  command = python3 edge.py finish\n"
        "build generated.h: generate generator.in\n"
        "build object: compile source.cc || generated.h\n"
        "build result: finish object\n"
        "default result\n",
        encoding="utf-8",
    )
    (directory / "edge.py").write_text(
        "import pathlib, sys\n"
        "p = pathlib.Path\n"
        "action = sys.argv[1]\n"
        "with p('trace').open('a') as f: f.write(action + '\\n')\n"
        "if action == 'generate':\n"
        "    content = p('generator.in').read_text().splitlines()[0]\n"
        "    if not p('generated.h').exists() or p('generated.h').read_text() != content:\n"
        "        p('generated.h').write_text(content)\n"
        "elif action == 'compile':\n"
        "    inputs = p(sys.argv[2]).read_text().split()\n"
        "    p('object').write_text('|'.join(p(name).read_text() for name in inputs))\n"
        "    p('object.d').write_text('object: ' + ' '.join(inputs) + '\\n')\n"
        "elif action == 'finish':\n"
        "    if not p('permit').exists(): sys.exit(1)\n"
        "    p('result').write_text(p('object').read_text() + ('|' + sys.argv[2] if len(sys.argv) > 2 else ''))\n",
        encoding="utf-8",
    )
    for name, value in (("generator.in", "generated\n"), ("header.h", "header"), ("source.cc", "source")):
        (directory / name).write_text(value, encoding="utf-8")


class NinjaParityTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        try:
            cls.triple = os.environ.get("TARGET") or shared_targets.native_target().triple
        except shared_targets.UnsupportedTargetError as error:
            raise unittest.SkipTest(str(error)) from error
        cls.gluon = toolchain.owned_tool_bin(REPO_ROOT, "gluon", cls.triple) / "ninja"
        cls.inputs = toolchain._input_paths(REPO_ROOT, cls.triple)
        cls.oracle = toolchain.prepare_ninja(REPO_ROOT, cls.triple, cls.inputs)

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

    def test_incremental_dependencies_restat_and_failure_resume_match_oracle(self):
        root = scratch(self)
        observations = []
        for name, executable in (("oracle", self.oracle), ("gluon", self.gluon)):
            directory = root / name
            write_incremental_fixture(directory)
            runs = []

            def build(
                executable: Path = executable,
                directory: Path = directory,
                runs: list[subprocess.CompletedProcess[str]] = runs,
            ) -> subprocess.CompletedProcess[str]:
                result = run_ninja(executable, directory, "-j4", "-v")
                runs.append(result)
                return result

            first = build()
            self.assertNotEqual(first.returncode, 0, first.stdout + first.stderr)
            self.assertFalse((directory / "result").exists())
            self.assertEqual((directory / "trace").read_text().splitlines(), ["generate", "compile", "finish"])
            (directory / "permit").write_text("yes", encoding="utf-8")
            resumed = build()
            self.assertEqual(resumed.returncode, 0, resumed.stdout + resumed.stderr)
            self.assertEqual((directory / "trace").read_text().splitlines(), ["generate", "compile", "finish", "finish"])
            self.assertEqual((directory / "result").read_text(), "generated|header|source")
            noop = build()
            self.assertEqual(noop.returncode, 0, noop.stdout + noop.stderr)
            self.assertIn("no work to do", noop.stdout)

            (directory / "generator.in").write_text("generated\nunchanged output\n", encoding="utf-8")
            make_newer(directory / "generator.in", directory / "generated.h")
            restat = build()
            self.assertEqual(restat.returncode, 0, restat.stdout + restat.stderr)
            self.assertEqual((directory / "trace").read_text().splitlines()[-1], "generate")
            self.assertIn("no work to do", build().stdout)

            (directory / "header.h").write_text("changed", encoding="utf-8")
            make_newer(directory / "header.h", directory / "object")
            changed = build()
            self.assertEqual(changed.returncode, 0, changed.stdout + changed.stderr)
            self.assertEqual((directory / "trace").read_text().splitlines()[-2:], ["compile", "finish"])
            self.assertEqual((directory / "result").read_text(), "generated|changed|source")
            self.assertIn("no work to do", build().stdout)
            (directory / "object").unlink()
            restored = build()
            self.assertEqual(restored.returncode, 0, restored.stdout + restored.stderr)
            self.assertEqual((directory / "trace").read_text().splitlines()[-2:], ["compile", "finish"])
            manifest = directory / "build.ninja"
            manifest.write_text(manifest.read_text().replace("python3 edge.py finish", "python3 edge.py finish configured"))
            configured = build()
            self.assertEqual(configured.returncode, 0, configured.stdout + configured.stderr)
            self.assertEqual((directory / "trace").read_text().splitlines()[-1], "finish")
            self.assertEqual((directory / "result").read_text(), "generated|changed|source|configured")
            self.assertIn("no work to do", build().stdout)
            observations.append((
                [result.returncode for result in runs],
                (directory / "trace").read_text(),
                (directory / "result").read_bytes(),
                [[line for line in command_lines(result.stdout) if line.startswith("python3 edge.py ")] for result in runs],
            ))
        self.assertEqual(observations[0], observations[1])

    def test_rust_multi_output_and_absolute_alias_match_oracle(self):
        root = scratch(self)
        observations = []
        for name, executable in (("oracle", self.oracle), ("gluon", self.gluon)):
            directory = root / name
            directory.mkdir()
            alias = directory / "libfixture.rlib"
            (directory / "build.ninja").write_text(
                "rule rustc\n"
                "  command = printf rlib > libfixture.rlib && printf rmeta > libfixture.rmeta && printf x >> trace\n"
                "rule use\n"
                "  command = cat libfixture.rmeta > result\n"
                "build libfixture.rlib libfixture.rmeta: rustc | unit.json\n"
                "  early_output_prefix = @ninja-early-output@\n"
                "build result: use libfixture.rmeta\n"
                f"build {alias}: phony libfixture.rlib\n"
                "default result\n",
                encoding="utf-8",
            )
            (directory / "unit.json").write_text("{}", encoding="utf-8")
            first = run_ninja(executable, directory, "-j4", "result", str(alias))
            self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
            self.assertEqual((directory / "result").read_text(), "rmeta")
            self.assertEqual((directory / "libfixture.rlib").read_text(), "rlib")
            self.assertIn("no work to do", run_ninja(executable, directory, "result", str(alias)).stdout)
            (directory / "libfixture.rmeta").unlink()
            rebuilt = run_ninja(executable, directory, "result", str(alias))
            self.assertEqual(rebuilt.returncode, 0, rebuilt.stdout + rebuilt.stderr)
            self.assertEqual((directory / "trace").read_text(), "xx")
            observations.append((first.returncode, rebuilt.returncode, (directory / "result").read_bytes()))
        self.assertEqual(observations[0], observations[1])

    def test_depth_one_pool_serializes_independent_jobs(self):
        root = scratch(self)
        for name, executable in (("oracle", self.oracle), ("gluon", self.gluon)):
            directory = root / name
            directory.mkdir()
            os.mkfifo(directory / "started")
            os.mkfifo(directory / "release")
            (directory / "build.ninja").write_text(
                "pool single\n"
                "  depth = 1\n"
                "rule first\n"
                "  command = printf 'x\\n' > started && read x < release && printf done > first\n"
                "  pool = single\n"
                "rule second\n"
                "  command = test -f first && printf done > second\n"
                "  pool = single\n"
                "rule release\n"
                "  command = read x < started && printf 'x\\n' > release && printf done > released\n"
                "build first: first\n"
                "build second: second\n"
                "build released: release\n"
                "default first second released\n",
                encoding="utf-8",
            )
            result = run_isolated([str(executable), "-j3"], directory)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual((directory / "second").read_text(), "done")

    def test_interrupted_build_resumes_like_oracle(self):
        root = scratch(self)
        observations = []
        for name, executable in (("oracle", self.oracle), ("gluon", self.gluon)):
            directory = root / name
            directory.mkdir()
            (directory / "build.ninja").write_text(
                "rule interrupted\n"
                "  command = exec python3 interrupt.py\n"
                "build result: interrupted\n"
                "default result\n",
                encoding="utf-8",
            )
            (directory / "interrupt.py").write_text(
                "import os, pathlib, signal\n"
                "marker = pathlib.Path('started')\n"
                "if not marker.exists():\n"
                "    marker.write_text('started')\n"
                "    os.kill(os.getppid(), signal.SIGINT)\n"
                "    signal.pause()\n"
                "pathlib.Path('result').write_text('complete')\n",
                encoding="utf-8",
            )
            interrupted = run_isolated([str(executable)], directory)
            self.assertNotEqual(interrupted.returncode, 0, interrupted.stdout + interrupted.stderr)
            self.assertFalse((directory / "result").exists())
            resumed = run_ninja(executable, directory)
            self.assertEqual(resumed.returncode, 0, resumed.stdout + resumed.stderr)
            self.assertEqual((directory / "result").read_text(), "complete")
            self.assertIn("no work to do", run_ninja(executable, directory).stdout)
            shell_status = interrupted.returncode if interrupted.returncode >= 0 else 128 - interrupted.returncode
            observations.append((shell_status, resumed.returncode, (directory / "result").read_bytes()))
        self.assertEqual(observations[0], observations[1])

    def test_bun_driver_propagates_executor_and_process_group_interrupts(self):
        root = scratch(self)
        source_dir = root / "source"
        (source_dir / "scripts").mkdir(parents=True)
        with tarfile.open(self.inputs["bun"], "r:gz") as archive:
            source_member = next(member for member in archive if len(Path(member.name).parts) == 3 and member.name.endswith("/scripts/build.ts"))
            source = archive.extractfile(source_member)
            assert source is not None
            with source:
                (source_dir / "scripts" / "build.ts").write_bytes(source.read())
        patch = (REPO_ROOT / "patches" / "bun" / "controlled-ninja.patch").read_text()
        file_header = "--- a/scripts/build.ts\n"
        driver_patch = file_header + patch.split(file_header, 1)[1].split("\n--- a/", 1)[0].rstrip("\n") + "\n"
        applied = subprocess.run(["patch", "-p1"], cwd=source_dir, input=driver_patch, text=True, capture_output=True, check=False)
        self.assertEqual(applied.returncode, 0, applied.stdout + applied.stderr)
        driver_source = (source_dir / "scripts" / "build.ts").read_text()
        branch = "if (ninja.status !== 0) {" + driver_source.split("    if (ninja.status !== 0) {", 1)[1].split("\n\n    if (args.timings)", 1)[0]
        bun = toolchain.prepare_bootstrap_bun(REPO_ROOT, self.triple, self.inputs)
        for mode in ("executor", "group"):
            for name, executable in (("oracle", self.oracle), ("gluon", self.gluon)):
                directory = root / f"{mode}-{name}"
                directory.mkdir()
                (directory / "build.ninja").write_text(
                    "rule interrupted\n  command = exec python3 interrupt.py\nbuild result: interrupted\ndefault result\n"
                )
                send_signal = "os.kill(os.getppid(), signal.SIGINT)" if mode == "executor" else "os.killpg(os.getpgrp(), signal.SIGINT)"
                (directory / "interrupt.py").write_text(
                    "import os, pathlib, signal\n"
                    "marker = pathlib.Path('started')\n"
                    "if not marker.exists():\n"
                    "    marker.write_text('started')\n"
                    f"    {send_signal}\n"
                    "    signal.pause()\n"
                    "pathlib.Path('result').write_text('complete')\n"
                )
                (directory / "driver.ts").write_text(
                    "import { spawnSync } from 'node:child_process';\n"
                    "const ninja = spawnSync(process.argv[2], [], { stdio: 'inherit' });\n"
                    "const quiet = false;\n"
                    f"function finish() {{ {branch} }}\n"
                    "finish();\n"
                )
                argv = [str(bun), "driver.ts", str(executable)]
                interrupted = run_isolated(argv, directory)
                shell_status = interrupted.returncode if interrupted.returncode >= 0 else 128 - interrupted.returncode
                self.assertEqual(shell_status, 130, interrupted.stdout + interrupted.stderr)
                self.assertFalse((directory / "result").exists())
                resumed = run_isolated(argv, directory)
                self.assertEqual(resumed.returncode, 0, resumed.stdout + resumed.stderr)
                self.assertEqual((directory / "result").read_text(), "complete")


if __name__ == "__main__":
    unittest.main()

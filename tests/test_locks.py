from __future__ import annotations

import hashlib
import io
import json
import signal
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest
import unittest.mock
import zipfile
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

from buildlib import locks, tools

from buildsys import fetch
from buildsys.lockmodel import (
    InputContractError,
    validate_sources,
    write_json_if_changed,
)
from buildsys.targets import SUPPORTED_TRIPLES
from buildsys.update_tip import (
    SourceFacts,
    UpdateError,
    locked_linux_headers,
    parse_sums,
    read_source_facts,
)

REPO_ROOT = Path(__file__).resolve().parents[1]
TRIPLE = "aarch64-apple-darwin"
BOOTSTRAP_NAME = "bun-darwin-aarch64.zip"


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def macho_zip(cputype: int = 0x0100000C) -> bytes:
    header = struct.pack("<IiiIIII", 0xFEEDFACF, cputype, 3, 2, 0, 0, 0) + b"\0" * 8
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as archive:
        archive.writestr("bun/bun", header)
    return buffer.getvalue()


def scratch(test: unittest.TestCase) -> Path:
    root = REPO_ROOT / ".work" / "tmp"
    root.mkdir(parents=True, exist_ok=True)
    temporary = tempfile.TemporaryDirectory(dir=root)
    test.addCleanup(temporary.cleanup)
    return Path(temporary.name)


class LockDocumentTest(unittest.TestCase):
    def test_lock_schemas_and_candidate_identity(self):
        for name in ("sources.lock.json", "bootstrap.lock.json"):
            document = json.loads((REPO_ROOT / name).read_text(encoding="utf-8"))
            self.assertEqual(document["schema_version"], 1, name)
            self.assertNotIn("comment", document, name)
        source = validate_sources(REPO_ROOT / "sources.lock.json").get("bun")
        self.assertRegex(str(source.extra["revision"]), r"^[0-9a-f]{40}$")
        bootstrap = json.loads((REPO_ROOT / "bootstrap.lock.json").read_text(encoding="utf-8"))
        self.assertEqual(bootstrap["upstream"]["revision"], source.extra["revision"])
        self.assertEqual(bootstrap["upstream"]["version"], source.version)
        self.assertRegex(bootstrap["rust"]["channel"], r"^nightly-\d{4}-\d{2}-\d{2}$")

    def test_required_input_roles_cover_every_target(self):
        lock = validate_sources(REPO_ROOT / "sources.lock.json")
        by_name = {item.name: item for item in lock.inputs}
        for triple in SUPPORTED_TRIPLES:
            for prefix in ("bun-bootstrap", "ninja-oracle", "kache", "kache-engine", "rust-rustc", "rust-cargo", "rust-std"):
                name = f"{prefix}-{triple}"
                self.assertIn(name, by_name)
                self.assertEqual(by_name[name].target, triple)
                self.assertIsNotNone(by_name[name].size)
        self.assertIn("rust-src", by_name)
        self.assertIsNone(by_name["rust-src"].target)

    def test_owned_tool_lock_covers_every_tool_on_every_target(self):
        lock = tools.load_lock(REPO_ROOT / ".github" / "tools.lock.json")
        self.assertEqual(set(lock.entries), {"gluon", "llvm", "cmake", "git", "cpython"})
        for entry in lock.entries.values():
            self.assertEqual(sorted(entry.assets), sorted(SUPPORTED_TRIPLES))
            for pin in entry.assets.values():
                self.assertGreater(pin.size, 0)
                self.assertRegex(pin.sha256, r"^[0-9a-f]{64}$")

    def test_buildlib_pin_agrees_everywhere(self):
        pinned = locks.load_sources(REPO_ROOT / "sources.lock.json").get("laputa-buildlib")
        self.assertIn(
            f'"laputa-buildlib=={pinned.version}"',
            (REPO_ROOT / "pyproject.toml").read_text(encoding="utf-8"),
        )
        self.assertIn(
            f'{{ url = "{pinned.url}", hash = "sha256:{pinned.sha256}" }}',
            (REPO_ROOT / "uv.lock").read_text(encoding="utf-8"),
        )
        wheel_lines = [
            line.split()
            for line in (REPO_ROOT / "bootstrap" / "python.lock").read_text(encoding="utf-8").splitlines()
            if line.startswith("wheel ")
        ]
        self.assertEqual(wheel_lines, [["wheel", pinned.url, pinned.sha256]])

    def test_json_writer_is_deterministic(self):
        root = scratch(self)
        path = root / "nested" / "lock.json"
        document = {"z": [1, True], "a": "café"}
        self.assertTrue(write_json_if_changed(path, document))
        first = path.read_bytes()
        self.assertFalse(write_json_if_changed(path, document))
        self.assertEqual(path.read_bytes(), first)
        self.assertEqual(first, b'{\n  "a": "caf\\u00e9",\n  "z": [\n    1,\n    true\n  ]\n}\n')


class ResolverUnitTest(unittest.TestCase):
    def source_facts(self, webkit_version):
        archive = scratch(self) / "bun.tar.gz"
        files = {
            "bun-deadbeef/package.json": b'{"version":"1.4.6"}',
            "bun-deadbeef/rust-toolchain.toml": b'[toolchain]\nchannel = "nightly-2026-11-14"\n',
            "bun-deadbeef/scripts/build/deps/webkit.ts": f'export const WEBKIT_VERSION = "{webkit_version}";\n'.encode(),
            "bun-deadbeef/scripts/build/ci-images/spec.ts": b'nodejs: {\n  version: "26.12.1",\n},\n',
        }
        with tarfile.open(archive, "w:gz") as tar:
            for name, payload in files.items():
                member = tarfile.TarInfo(name)
                member.size = len(payload)
                tar.addfile(member, io.BytesIO(payload))
        return read_source_facts(archive)

    def test_source_facts_read_pinned_files_from_github_archive_layout(self):
        revision = "0a29185701b5388b499ea9112f5003a3549e3423"
        for webkit_version in (revision, f"autobuild-{revision}"):
            with self.subTest(webkit_version=webkit_version):
                self.assertEqual(
                    self.source_facts(webkit_version),
                    SourceFacts("1.4.6", "nightly-2026-11-14", revision, "26.12.1"),
                )

    def test_source_facts_refuse_a_webkit_preview(self):
        with self.assertRaisesRegex(UpdateError, "incomplete"):
            self.source_facts("autobuild-preview-pr-123-0a291857")

    def test_update_keeps_the_hand_pinned_linux_headers(self):
        kept = locked_linux_headers(REPO_ROOT)
        self.assertEqual(
            [item["name"] for item in kept],
            [f"linux-headers-{triple}" for triple in SUPPORTED_TRIPLES if triple.endswith("-linux-musl")],
        )
        root = scratch(self)
        (root / "sources.lock.json").write_text('{"schema_version": 1, "inputs": []}', encoding="utf-8")
        with self.assertRaisesRegex(UpdateError, "linux-headers"):
            locked_linux_headers(root)

    def test_parse_sums_requires_sha256_lines(self):
        self.assertEqual(parse_sums(f"{'a' * 64}  asset.zip\n"), {"asset.zip": "a" * 64})
        with self.assertRaisesRegex(Exception, "checksum"):
            parse_sums("not a checksum\n")


class ServedBytes:
    def __init__(self, payload: bytes, *, announced: int | None = None, write_bytes: int | None = None):
        self.payload = payload
        self.announced = len(payload) if announced is None else announced
        self.write_bytes = len(payload) if write_bytes is None else write_bytes
        self.requests = 0

    def handler(self):
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                outer.requests += 1
                self.send_response(200)
                self.send_header("Content-Length", str(outer.announced))
                self.end_headers()
                self.wfile.write(outer.payload[:outer.write_bytes])

            def log_message(self, format, *args):
                pass

        return Handler


class FetchContractTest(unittest.TestCase):
    def serve(self, server_state: ServedBytes):
        server = HTTPServer(("127.0.0.1", 0), server_state.handler())
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)
        return server

    def item(self, root: Path, payload: bytes, *, size: int | None = None, digest: str | None = None, target: str = TRIPLE, filename: str = BOOTSTRAP_NAME) -> locks.Input:
        state = ServedBytes(payload)
        server = self.serve(state)
        url = f"http://127.0.0.1:{server.server_port}/{filename}"
        return locks.Input(
            name=f"bun-bootstrap-{target}",
            version="1.4.5",
            sha256=sha256(payload) if digest is None else digest,
            urls=(url,),
            size=len(payload) if size is None else size,
            role="bootstrap",
            target=target,
        )

    def test_successful_fetch_writes_ready_once_and_reuses_verified_cache(self):
        root = scratch(self)
        payload = macho_zip()
        item = self.item(root, payload)
        first = fetch.fetch_input_set(root, TRIPLE, [item])
        ready = fetch.ready_path(root, TRIPLE)
        initial_bytes = ready.read_bytes()
        second = fetch.fetch_input_set(root, TRIPLE, [item])
        self.assertEqual(first["target"], TRIPLE)
        self.assertEqual(second["target"], TRIPLE)
        self.assertEqual(ready.read_bytes(), initial_bytes)
        self.assertTrue((root / ".work" / "downloads" / item.sha256 / BOOTSTRAP_NAME).is_file())

    def test_bad_digest_fails_without_making_inputs_ready(self):
        root = scratch(self)
        item = self.item(root, b"actual", digest="0" * 64)
        with self.assertRaisesRegex(fetch.FetchInputsError, "sha256"):
            fetch.fetch_input_set(root, TRIPLE, [item])
        self.assertFalse(fetch.ready_path(root, TRIPLE).exists())

    def test_bad_size_fails_without_making_inputs_ready(self):
        root = scratch(self)
        item = self.item(root, b"actual", size=1)
        with self.assertRaisesRegex(fetch.FetchInputsError, "pinned 1 bytes"):
            fetch.fetch_input_set(root, TRIPLE, [item])
        self.assertFalse(fetch.ready_path(root, TRIPLE).exists())

    def test_wrong_architecture_fails_before_download_without_ready(self):
        root = scratch(self)
        item = self.item(root, macho_zip(), target="x86_64-unknown-linux-musl", filename="bun-linux-x64-musl.zip")
        with self.assertRaisesRegex(InputContractError, "executable architecture"):
            fetch.fetch_input_set(root, "x86_64-unknown-linux-musl", [item])
        self.assertFalse(fetch.ready_path(root, "x86_64-unknown-linux-musl").exists())

    def test_incomplete_fetch_fails_without_making_inputs_ready(self):
        root = scratch(self)
        payload = b"complete payload"
        state = ServedBytes(payload, write_bytes=4)
        server = self.serve(state)
        item = locks.Input(
            name=f"bun-bootstrap-{TRIPLE}",
            version="1.4.5",
            sha256=sha256(payload),
            urls=(f"http://127.0.0.1:{server.server_port}/{BOOTSTRAP_NAME}",),
            size=len(payload),
            role="bootstrap",
            target=TRIPLE,
        )
        with self.assertRaisesRegex(fetch.FetchInputsError, "served 4 bytes"):
            fetch.fetch_input_set(root, TRIPLE, [item])
        self.assertFalse(fetch.ready_path(root, TRIPLE).exists())

    def test_failed_refetch_preserves_the_last_verified_ready_state(self):
        root = scratch(self)
        good = self.item(root, macho_zip())
        fetch.fetch_input_set(root, TRIPLE, [good])
        before = fetch.ready_path(root, TRIPLE).read_bytes()
        bad = self.item(root, b"bad", digest="0" * 64)
        with self.assertRaises(fetch.FetchInputsError):
            fetch.fetch_input_set(root, TRIPLE, [bad])
        self.assertEqual(fetch.ready_path(root, TRIPLE).read_bytes(), before)


class ControllerCliTest(unittest.TestCase):
    def test_bare_invocation_prints_schema_driven_complete_help(self):
        import build

        stdout = io.StringIO()
        with unittest.mock.patch("sys.stdout", stdout):
            self.assertEqual(build.main([]), 0)
        help_text = stdout.getvalue()
        self.assertIn("command reference:", help_text)
        for spec in build.COMMAND_SPECS:
            self.assertIn(f"example: build.py {spec.example}", help_text)
            build.parser().parse_args(spec.example.split())

    def test_interrupt_notice_dies_by_sigint(self):
        completed = subprocess.run(
            [sys.executable, "-c", "import build; build.interrupted()"],
            cwd=REPO_ROOT,
            check=False,
            capture_output=True,
            text=True,
        )
        self.assertEqual(completed.returncode, -signal.SIGINT)
        self.assertIn("interrupted: verified state is retained", completed.stderr)

    def test_usage_error_exits_two_without_a_traceback(self):
        import build

        with self.assertRaises(SystemExit) as caught, unittest.mock.patch("sys.stderr", io.StringIO()):
            build.main(["fetch", "--bad-option"])
        self.assertEqual(caught.exception.code, 2)


if __name__ == "__main__":
    unittest.main()

##! Packaging provenance and archive verification invariants.

use bunbuild_lib
use common
use hashing
use package_lib
use process_lib
use product_lib
use release_assets
use release_lib
use support
use toolchain_lib
use verify_lib

const TRIPLE = "aarch64-apple-darwin"
const REVISION = "eb788fcfeac80f6e701a25086672237775e02fe3"
const VERSION = "1.4.6-dev.eb788fcf"

type Fixture = {root: Path, tree: Path, dist: Path, archive: Path, manifest_path: Path}
type PackageSource = {source: Path, build: Path, prepared: bunbuild_lib.Prepared}

proc fake_qualifier(
  root: Path,
  triple: Str,
  executable: Path,
  work: Path,
  upstream_version: Str,
  revision: Str,
) -> Result[Map[Any], Error] {
  let _ = root
  let _ = triple
  let _ = work
  var result: Map[Any] = {}
  result = result.set("executable", executable.display())
  result = result.set("upstream_version", upstream_version)
  result = result.set("revision", revision)
  Ok(result)
}

proc failing_qualifier(
  root: Path,
  triple: Str,
  executable: Path,
  work: Path,
  upstream_version: Str,
  revision: Str,
) -> Result[Map[Any], Error] {
  let _ = root
  let _ = triple
  let _ = executable
  let _ = work
  let _ = upstream_version
  let _ = revision
  Err(error.failure("sqlite: missing"))
}

proc failing_logger(
  command: List[Any],
  cwd: Path,
  env: Map[Bytes],
  log: Path,
) -> Result[process_lib.RunResult, Error] {
  let _ = command
  let _ = cwd
  let _ = env
  let _ = log
  Err(error.failure("failed"))
}

proc fixture_root(ctx: TestContext, name: Str) -> Result[Fixture, Error] {
  let root = support.fixture_root(ctx, name)?
  var upstream: Map[Any] = {}
  upstream = upstream.set("revision", REVISION)
  upstream = upstream.set("distribution_version", VERSION)
  upstream = upstream.set("webkit_revision", "0a29185701b5388b499ea9112f5003a3549e3423")
  var bootstrap: Map[Any] = {}
  bootstrap = bootstrap.set("upstream", upstream)
  common.write_json_atomic(root / "bootstrap.lock.json", bootstrap)?
  (root / "sources.lock.json").write("{\"schema_version\": 1, \"inputs\": []}\n")?
  let tree = root / "tree"
  (tree / "bin").mkdir(parents: true)?
  let executable = tree / "bin" / "bun"
  executable.write(
    "#!/bin/sh\n"
    + "if [ \"$1\" = --version ]; then echo 1.4.6; exit 0; fi\n"
    + "if [ \"$1\" = --revision ]; then echo 1.4.6+eb788fcfe; exit 0; fi\n"
    + "if [ \"$1\" = -e ]; then echo 42; exit 0; fi\n"
    + "exit 1\n")?
  executable.chmod(0o755)?
  let dist = root / "dist" / TRIPLE
  dist.mkdir(parents: true)?
  let archive = dist / product_lib.archive_name(VERSION, TRIPLE)?
  let _ = release_assets.create_archive(tree, archive, mtime: 0, prefix: "bun")?
  var extra: Map[Any] = {}
  extra = extra.set("archive", archive.name())
  extra = extra.set("sha256", hashing.sha256_file(archive)?)
  extra = extra.set("size", fs.stat(archive)?.size)
  let provenance = release_lib.provenance(root, TRIPLE)?
  for key in provenance.keys() |> sort |> collect() {
    extra = extra.set(key, provenance.get(key)?)
  }
  let manifest = release_assets.build_manifest(
    "bun", VERSION, TRIPLE, REVISION, hashing.sha256_file(root / "sources.lock.json")?, extra)?
  let manifest_path = release_assets.write_manifest(dist, manifest)?
  Ok(Fixture(root:, tree:, dist:, archive:, manifest_path:))
}

proc prepared_for(root: Path, source: Path, build_dir: Path) -> bunbuild_lib.Prepared {
  var vendor: Map[Path] = {}
  let language = toolchain_lib.LanguageInputs(
    rust: root / ".work" / "rust", bootstrap_bun: build_dir / "bootstrap", source: source,
    cargo_home: root / ".work" / "cargo", inventory: root / ".work" / "inventory.json",
    bun_install_cache: root / ".work" / "bun-install-cache", vendor: vendor,
  )
  var inputs: Map[Path] = {}
  bunbuild_lib.Prepared(
    inputs: inputs, language: language, webkit: root / ".work" / "webkit",
    llvm_bin: root / ".work" / "llvm" / "bin", gluon_bin: root / ".work" / "bin",
    cmake_bin: root / ".work" / "bin", git_bin: root / ".work" / "bin", sysroot: null,
    build_dir: build_dir, cache: "off", kache: null, cache_dir: root / ".work" / "cache",
    nodejs_headers: root / ".work" / "cache", icu: null,
  )
}

proc prepare_package_source(
  fixture: Fixture,
) -> Result[PackageSource, Error] {
  let root = fixture.root
  let source = root / "source"
  source.mkdir()?
  (source / "LICENSE.md").write("license")?
  let build = root / "build"
  build.mkdir()?
  let _ = fs.copy_file(fixture.tree / "bin" / "bun", build / "bun", overwrite: true)?
  (build / "bun").chmod(0o755)?
  let prepared = prepared_for(root, source, build)
  Ok(PackageSource(source:, build:, prepared:))
}

proc write_build_record(root: Path, triple: Str, build: Path) -> Result[Unit, Error] {
  let identity = release_lib.build_identity(root)?
  var record: Map[Any] = identity
  record = record.set("target", triple)
  record = record.set("sha256", hashing.sha256_file(build / "bun")?)
  common.write_json_atomic(root / ".work" / "build-record" / f"{triple}.json", record)?
  Ok(())
}

test packaged_provenance_binds_candidate_and_target_tools { |ctx|
  let fixture = fixture_root(ctx, "provenance")?
  let root = fixture.root
  let parts = prepare_package_source(fixture)?
  write_build_record(root, TRIPLE, parts.build)?
  let packaged = package_lib.package(root, TRIPLE, parts.prepared)?
  assert packaged.get("archive")?.require(Str)? == fixture.archive.display()
  let manifest = support.json_object(fixture.manifest_path.read_text()?)?
  assert manifest.get("candidate_identity")?.require(Str)? == release_lib.candidate_identity(root)?
  let toolchain = manifest.get("toolchain")?.require(Map[Any])?
  let owned = toolchain.get("owned_tools")?.require(Map[Any])?
  let gluon = owned.get("gluon")?.require(Map[Any])?
  let asset = gluon.get("asset")?.require(Map[Any])?
  assert asset.get("name")?.require(Str)? == "gluon-aarch64-apple-darwin.tar.xz"
  let text = fixture.manifest_path.read_text()?
  assert !(root.display() in text), "manifest records the checkout path"
  let record = verify_lib.verify(root, TRIPLE, null, fake_qualifier)?
  let qualification = record.get("qualification")?.require(Map[Any])?
  assert qualification.get("upstream_version")?.require(Str)? == "1.4.6"
  let patch = root / "patches" / "bun" / "controlled-ninja.patch"
  patch.write(patch.read_bytes()?.decode_lossy() + "changed")?
  match verify_lib.verify(root, TRIPLE, null, fake_qualifier) {
    Ok(_) => test.fail("a changed candidate verified")
    Err(failure) => assert "candidate_identity" in failure.message, failure.message
  }
}

test package_rejects_a_binary_built_before_a_lock_change { |ctx|
  let fixture = fixture_root(ctx, "stale")?
  let root = fixture.root
  let parts = prepare_package_source(fixture)?
  write_build_record(root, TRIPLE, parts.build)?
  let lock = root / ".github" / "tools.lock.json"
  let original_lock = lock.read_bytes()?
  lock.write(bytes.concat([original_lock, bytes.from_text(" ")])?)
  match package_lib.package(root, TRIPLE, parts.prepared) {
    Ok(_) => test.fail("a stale candidate packaged")
    Err(failure) => assert "candidate_identity" in failure.message, failure.message
  }
  lock.write(original_lock)?
  (parts.build / "bun").write("changed executable")?
  match package_lib.package(root, TRIPLE, parts.prepared) {
    Ok(_) => test.fail("a changed executable packaged")
    Err(failure) => assert "executable does not match" in failure.message, failure.message
  }
  let record_path = root / ".work" / "build-record" / f"{TRIPLE}.json"
  record_path.remove(missing_ok: true)?
  match package_lib.package(root, TRIPLE, parts.prepared) {
    Ok(_) => test.fail("packaging without a build record succeeded")
    Err(failure) => assert "build first" in failure.message, failure.message
  }
  (parts.build / "bun").write("#!/bin/sh\nexit 0\n")?
  (parts.build / "bun").chmod(0o755)?
  let linux_build = root / "linux-build"
  linux_build.mkdir(parents: true)?
  (linux_build / "bun").write("#!/bin/sh\nexit 0\n")?
  (linux_build / "bun").chmod(0o755)?
  (linux_build / "build.ninja").write("rule x\n")?
  let linux_prepared = prepared_for(root, parts.source, linux_build)
  write_build_record(root, TRIPLE, parts.build)?
  record_path.remove(missing_ok: true)?
  let linux_record = root / ".work" / "build-record" / "x86_64-unknown-linux-musl.json"
  linux_record.remove(missing_ok: true)?
  match bunbuild_lib.build(root, "x86_64-unknown-linux-musl", 2, "off", linux_prepared, failing_logger) {
    Ok(_) => test.fail("a failed build was accepted")
    Err(failure) => assert "failed" in failure.message, failure.message
  }
  assert !(linux_record.exists() ?? false)
  match package_lib.package(root, TRIPLE, parts.prepared) {
    Ok(_) => test.fail("packaging after failure succeeded")
    Err(failure) => assert "build first" in failure.message, failure.message
  }
}

test verify_qualifies_the_extracted_executable { |ctx|
  let fixture = fixture_root(ctx, "verify-args")?
  let record = verify_lib.verify(fixture.root, TRIPLE, null, fake_qualifier)?
  let qualification = record.get("qualification")?.require(Map[Any])?
  assert qualification.get("executable")?.require(Str)?
    == (fixture.root / ".work" / "verify" / TRIPLE / "extracted" / "bun" / "bin" / "bun").display()
  assert qualification.get("upstream_version")?.require(Str)? == "1.4.6"
  assert qualification.get("revision")?.require(Str)? == REVISION
  assert common.is_file(fixture.root / ".work" / "verify" / TRIPLE / "verify-record.json")
}

test verify_fails_when_qualification_fails { |ctx|
  let fixture = fixture_root(ctx, "verify-fail")?
  match verify_lib.verify(fixture.root, TRIPLE, null, failing_qualifier) {
    Ok(_) => test.fail("a failed qualification was accepted")
    Err(failure) => assert "sqlite: missing" in failure.message, failure.message
  }
}

test verify_rejects_a_manifest_for_another_source_revision { |ctx|
  let fixture = fixture_root(ctx, "verify-revision")?
  var manifest = support.json_object(fixture.manifest_path.read_text()?)?
  manifest = manifest.set("source_revision", support.repeated("0", 40))
  common.write_json_atomic(fixture.manifest_path, manifest)?
  match verify_lib.verify(fixture.root, TRIPLE, null, fake_qualifier) {
    Ok(_) => test.fail("a manifest for another revision verified")
    Err(failure) => assert "pinned upstream Bun revision" in failure.message, failure.message
  }
}

test verify_rejects_archive_bytes_that_no_longer_match_the_manifest { |ctx|
  let fixture = fixture_root(ctx, "verify-bytes")?
  fixture.archive.write("corrupt")?
  match verify_lib.verify(fixture.root, TRIPLE, null, fake_qualifier) {
    Ok(_) => test.fail("corrupt archive bytes verified")
    Err(failure) => assert "SHA-256" in failure.message, failure.message
  }
}

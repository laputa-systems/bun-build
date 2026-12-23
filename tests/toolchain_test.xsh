##! Toolchain identity, WebKit acquisition and kernel headers.

use common
use hashing
use process_lib
use support
use toolchain_lib
use webkit_lib

let KACHE_TRIPLE = "x86_64-unknown-linux-musl"

proc make_tarball(archive: Path, root: Path, entries: List[Str]) -> Result[Unit, Error] {
  var mut_command: List[Any] = ["tar", "-caf", archive, "-C", root]
  for entry in entries {
    mut_command += [entry]
  }
  let _ = process_lib.run_checked(mut_command)?
  Ok(())
}

test vendored_source_identity_matches_upstream_algorithm {
  let commit = "ed81866f163f0c7026aa6fd8388adf37242eb32a"
  let patches = ["first\r\npatch", "second\npatch"]
  var chunks: List[Bytes] = [bytes.from_text(commit)]
  for content in patches {
    chunks += [bytes.from_text("\u{0}")]
    chunks += [bytes.from_text(content.replace("\r\n", with: "\n"))]
  }
  let expected = hash.sha256(bytes.concat(chunks)?).hex()[0..16]
  assert toolchain_lib.vendored_source_identity(commit, patches)? == expected
  let other = "725ce499aa9b71e38b7a2d0a9fbb6d7294a4079e"
  assert toolchain_lib.vendored_source_identity(other, ["a"])?
    != toolchain_lib.vendored_source_identity(other, ["b"])?
}

test a_downloaded_tool_becomes_executable_and_keeps_its_other_bits { |ctx|
  let tool = support.scratch(ctx, "ensure-executable")? / "tool"
  tool.write("payload")?
  tool.chmod(0o640)?
  common.ensure_executable(tool)?
  assert fs.stat(tool)?.mode.bit_and(0o7777) == 0o740
}

test webkit_revision_rejects_invalid_shape { |ctx|
  let root = support.scratch(ctx, "webkit-revision")?
  var upstream: Map[Any] = {}
  upstream = upstream.set("webkit_revision", "not-a-commit")
  var document: Map[Any] = {}
  document = document.set("upstream", upstream)
  common.write_json_atomic(root / "bootstrap.lock.json", document)?
  match webkit_lib.webkit_revision(root) {
    Ok(_) => test.fail("an invalid WebKit revision was accepted")
    Err(_) => {}
  }
}

test git_environment_filters_git_variables_and_https_helper_needs_executable { |ctx|
  let root = support.scratch(ctx, "https-helper")?
  let owned = root / "owned"
  let host = root / "host"
  for directory in [owned, host] {
    (directory / "helpers").mkdir(parents: true)?
    let git = directory / "git"
    let script = r"""#!/bin/sh
printf "%s\n" "${0%/*}/helpers"
"""
    git.write(script)?
    git.chmod(0o755)?
  }
  let helper = host / "helpers" / "git-remote-https"
  helper.write("")?
  let base = process_lib.current_environment()?
  var injected = process_lib.environment_set(base, "GIT_CONFIG_COUNT", "1")
  injected = process_lib.environment_set(injected, "GIT_EXEC_PATH", (root / "wrong-exec").display())
  injected = process_lib.environment_set(injected, "PATH", host.display())
  let git = owned / "git"
  let env = webkit_lib.git_environment(git, injected)?
  assert process_lib.environment_get(env, "GIT_CONFIG_COUNT") == null
  assert process_lib.environment_get(env, "GIT_EXEC_PATH") == null
  assert (process_lib.environment_get(env, "GIT_CONFIG_GLOBAL") ?? "") == "/dev/null"
  assert (process_lib.environment_get(env, "GIT_CONFIG_NOSYSTEM") ?? "") == "1"
  assert (process_lib.environment_get(env, "GIT_TERMINAL_PROMPT") ?? "") == "0"
  let path_value = process_lib.environment_get(env, "PATH") ?? ""
  assert path_value.starts_with(owned.display()), path_value
  match webkit_lib.https_helper(git, root, env) {
    Ok(_) => test.fail("a non-executable helper was accepted")
    Err(failure) => assert "HTTPS transport is unavailable" in failure.message, failure.message
  }
  helper.chmod(0o755)?
  assert webkit_lib.https_helper(git, root, env)? == helper
  let target = host / "helpers" / "git-remote-http"
  helper.rename(to: target)?
  fs.symlink(Path("git-remote-http"), helper)?
  assert webkit_lib.https_helper(git, root, env)? == helper
}

test restored_checkout_refreshes_stats_and_rejects_tracked_changes { |ctx|
  let executable = process.which("git")
  if executable is Err(_) {
    test.skip("a host Git is required for the restored checkout fixture")?
  }
  let git = executable ?? Path("git")
  let env = webkit_lib.git_environment(git)?
  let root = support.scratch(ctx, "restored")?
  let source = root / "source"
  source.mkdir()?
  let _ = webkit_lib.git_command(git, source, ["init", "-q", "--object-format=sha1"], env)?
  (source / "fixture").write("pinned\n")?
  let _ = webkit_lib.git_command(git, source, ["add", "fixture"], env)?
  let _ = webkit_lib.git_command(git, source,
    ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "source"], env)?
  let revision = webkit_lib.git_command(git, source, ["rev-parse", "HEAD"], env)?
  (source / ".git" / "buildsys-webkit").write(revision + "\n")?
  let restored = root / "restored"
  let _ = fs.copy_tree(source, restored, parents: true, overwrite: true, follow_symlinks: false)?
  let fixture = restored / "fixture"
  assert fs.stat(source / "fixture")?.ino != fs.stat(fixture)?.ino
  (restored / "generated").write("")?
  (restored / ".git" / "index.lock").write("")?
  assert webkit_lib.valid_checkout(git, restored, revision, env)
  (restored / ".git" / "index.lock").remove()?
  fixture.write("edited\n")?
  assert !webkit_lib.valid_checkout(git, restored, revision, env)
  let _ = webkit_lib.git_command(git, restored, ["add", "fixture"], env)?
  let _ = fs.copy_file(source / "fixture", fixture, overwrite: true)?
  assert !webkit_lib.valid_checkout(git, restored, revision, env)
}

test https_helper_is_scoped_and_unverified_checkout_is_removed { |ctx|
  let host_git = process.which("git")
  if host_git is Err(_) {
    test.skip("a host Git is required for the shallow fetch fixture")?
  }
  let git = host_git ?? Path("git")
  let root = support.scratch(ctx, "webkit-fetch")?
  let donor = root / "donor"
  donor.mkdir()?
  let base_env = webkit_lib.git_environment(git)?
  let _ = webkit_lib.git_command(git, donor, ["init", "-q", "--object-format=sha1"], base_env)?
  (donor / "fixture").write("locked source\n")?
  let _ = webkit_lib.git_command(git, donor, ["add", "fixture"], base_env)?
  let _ = webkit_lib.git_command(git, donor,
    ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "source"], base_env)?
  let head = webkit_lib.git_command(git, donor, ["rev-parse", "HEAD"], base_env)?
  let wrong = support.repeated("1", 40)
  for revision in [head, wrong] {
    let _ = webkit_lib.git_command(git, donor, ["tag", f"autobuild-{revision}"], base_env)?
  }
  let owned = root / "owned"
  let helpers = owned / "helpers"
  helpers.mkdir(parents: true)?
  let helper = helpers / "git-remote-https"
  helper.write("#!/bin/sh\nexit 1\n")?
  helper.chmod(0o755)?
  let log = root / "fake-git.log"
  let donor_uri = f"file://{donor.display()}"
  let script = [
    "#!/bin/sh",
    f"real=\"{git.display()}\"",
    f"helper=\"{helper.display()}\"",
    f"donor=\"{donor_uri}\"",
    f"log=\"{log.display()}\"",
    r"""case "$1" in""",
    f"  --exec-path) printf '%s\\n' \"{helpers.display()}\"; exit 0;;",
    "esac",
    r"""if [ "$1" = fetch ]; then""",
    r"""  if [ -z "${GIT_EXEC_PATH-}" ]; then echo "missing GIT_EXEC_PATH" >> "$log"; exit 1; fi""",
    r"""  if [ ! -L "$GIT_EXEC_PATH/git-remote-https" ]; then echo "missing helper link" >> "$log"; exit 1; fi""",
    r"""  if [ "$(readlink "$GIT_EXEC_PATH/git-remote-https")" != "$helper" ]; then echo "wrong helper" >> "$log"; exit 1; fi""",
    r"""  if [ "${GIT_ALLOW_PROTOCOL-}" != "https" ]; then echo "wrong protocol" >> "$log"; exit 1; fi""",
    r"""  ref=$5""",
    r"""  unset GIT_EXEC_PATH""",
    r"""  GIT_ALLOW_PROTOCOL=file exec "$real" fetch --depth=1 --no-tags "$donor" $ref""",
    "fi",
    r"""if [ -n "${GIT_CONFIG_COUNT-}" ]; then echo "GIT_CONFIG_COUNT leaked" >> "$log"; exit 1; fi""",
    r"""if [ -n "${GIT_EXEC_PATH-}" ]; then echo "GIT_EXEC_PATH leaked" >> "$log"; exit 1; fi""",
    r"""exec "$real" "$@" """,
  ].join(separator: "\n") + "\n"
  let fake_git = owned / "git"
  fake_git.write(script)?
  fake_git.chmod(0o755)?
  for revision in [head, wrong] {
    var upstream: Map[Any] = {}
    upstream = upstream.set("webkit_revision", revision)
    var document: Map[Any] = {}
    document = document.set("upstream", upstream)
    common.write_json_atomic(root / "bootstrap.lock.json", document)?
    if revision == head {
      let result = webkit_lib.prepare_webkit(root, "x86_64-unknown-linux-musl", fake_git)?
      assert (result / "fixture").read_text()? == "locked source\n"
      let shallow = webkit_lib.git_command(git, result, ["rev-parse", "--is-shallow-repository"], base_env)?
      assert shallow == "true", shallow
      let leftovers = (result / ".git").glob("https-*")?
      assert leftovers.len() == 0
    } else {
      match webkit_lib.prepare_webkit(root, "x86_64-unknown-linux-musl", fake_git) {
        Ok(_) => test.fail("a mismatched WebKit revision was accepted")
        Err(failure) => assert f"not pinned {wrong}" in failure.message, failure.message
      }
    }
  }
  let entries = fs.children(root / ".work" / "src")? |> collect()
  let names = [entry.name for entry in entries]
  assert names == [f"webkit-{head}"], names.join(separator: ",")
}

test install_linux_headers_merges_usr_include { |ctx|
  let root = support.scratch(ctx, "linux-headers")?
  let payload = root / "payload" / "usr" / "include" / "linux"
  payload.mkdir(parents: true)?
  (payload / "fs.h").write("/* fixture */\n")?
  let archive = root / "headers.tar.gz"
  make_tarball(archive, root / "payload", ["usr"])?
  let sysroot = root / "sysroot"
  (sysroot / "usr" / "include").mkdir(parents: true)?
  toolchain_lib.install_linux_headers(archive, sysroot)?
  assert common.is_file(sysroot / "usr" / "include" / "linux" / "fs.h")
}

test install_linux_headers_rejects_an_archive_without_kernel_headers { |ctx|
  let root = support.scratch(ctx, "linux-headers-bad")?
  let payload = root / "payload" / "usr" / "include"
  payload.mkdir(parents: true)?
  (payload / "stdio.h").write("fixture")?
  let archive = root / "empty.tar.gz"
  make_tarball(archive, root / "payload", ["usr/include/stdio.h"])?
  match toolchain_lib.install_linux_headers(archive, root / "sysroot") {
    Ok(_) => test.fail("an archive without kernel headers was accepted")
    Err(failure) => assert "linux/fs.h" in failure.message, failure.message
  }
}

proc kache_archive(root: Path, layout: Str, product: Str, members: List[Str]) -> Result[Path, Error] {
  let payload = root / layout / f"{product}-payload"
  payload.mkdir(parents: true)?
  for member in members {
    let path = payload / member
    path.write(f"{layout} {member}\n")?
    path.chmod(if member.starts_with("kache") and !member.ends_with(".json") { 0o755 } else { 0o644 })?
  }
  let archive = root / layout / f"{product}-{KACHE_TRIPLE}-static.tar.xz"
  make_tarball(archive, payload, members)?
  Ok(archive)
}

test prepare_kache_selects_the_member_named_after_the_archive { |ctx|
  let root = support.scratch(ctx, "kache-layouts")?
  for layout in ["binary-only", "with-notices"] {
    var inputs: Map[Path] = {}
    for product in ["kache", "kache-engine"] {
      let name = f"{product}-{KACHE_TRIPLE}-static"
      let notices = if layout == "with-notices" { ["LICENSE", "THIRD-PARTY-NOTICES.txt", f"{name}.spdx.json"] } else { [] }
      inputs = inputs.set(f"{product}-{KACHE_TRIPLE}", kache_archive(root, layout, product, [name] + notices)?)
    }
    let prepared = toolchain_lib.prepare_kache(root, KACHE_TRIPLE, inputs)?
    for product in ["kache", "kache-engine"] {
      let executable = prepared.get(product)?
      assert executable.name() == product
      assert executable.read_text()? == f"{layout} {product}-{KACHE_TRIPLE}-static\n"
    }
  }
}

test prepare_kache_refuses_an_archive_without_its_named_member { |ctx|
  let root = support.scratch(ctx, "kache-missing-member")?
  let archive = kache_archive(root, "misnamed", "kache", ["kache-other"])?
  var inputs: Map[Path] = {}
  inputs = inputs.set(f"kache-{KACHE_TRIPLE}", archive)
  match toolchain_lib.prepare_kache(root, KACHE_TRIPLE, inputs) {
    Ok(_) => test.fail("an archive without its named member was accepted")
    Err(failure) => assert f"kache archive has no member kache-{KACHE_TRIPLE}-static" in failure.message
  }
}

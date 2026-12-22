##! Commit-verified shallow acquisition of the pinned WebKit source.

use common
use process_lib
use toolchain_lib

## The upstream WebKit repository.
export const WEBKIT_REPOSITORY = "https://github.com/oven-sh/WebKit.git"

## Run one owned Git command and trim its stdout.
export proc git_command(git: Path, cwd: Path, command_args: List[Str], env: Map[Bytes]) -> Result[Str, Error] {
  let result = process_lib.run_checked([git, @command_args], cwd: cwd, env: env)?
  let text = match result.stdout.utf8() {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"git output is not UTF-8: {failure.message}")) }
  }
  Ok(text.trim())
}

## The Git environment without user or system configuration.
export proc git_environment(git: Path, base_environment: Map[Bytes]? = null) -> Result[Map[Bytes], Error] {
  let current = if let passed = base_environment {
    passed
  } else {
    process_lib.current_environment()?
  }
  var environment: Map[Bytes] = {}
  for name in current.keys() |> sort |> collect() {
    if !name.starts_with("GIT_") {
      environment = environment.set(name, current.get(name)?)
    }
  }
  let existing_path = process_lib.environment_get(environment, "PATH") ?? "/bin:/usr/bin"
  let git_parent = git.parent().display()
  environment = process_lib.environment_set(environment, "GIT_CONFIG_GLOBAL", "/dev/null")
  environment = process_lib.environment_set(environment, "GIT_CONFIG_NOSYSTEM", "1")
  environment = process_lib.environment_set(environment, "GIT_TERMINAL_PROMPT", "0")
  environment = process_lib.environment_set(environment, "PATH", f"{git_parent}:{existing_path}")
  Ok(environment)
}

proc executable_file(path: Path) -> Bool {
  (path.is_file() ?? false) and (fs.access(path, execute: true) ?? false)
}

## Locate a host `git-remote-https` helper for the owned Git.
export proc https_helper(git: Path, cwd: Path, env: Map[Bytes]) -> Result[Path, Error] {
  let search_path = process_lib.environment_get(env, "PATH") ?? "/bin:/usr/bin"
  var directories: List[Str] = []
  for entry in search_path.split(separator: ":") {
    if entry != "" and entry not in directories {
      directories += [entry]
    }
  }
  for directory in directories {
    let candidate = path.absolute(Path(directory) / "git")?
    if !executable_file(candidate) {
      continue
    }
    let exec_path = match git_command(candidate, cwd, ["--exec-path"], env) {
      Ok(value) => value
      Err(_) => { continue }
    }
    let helper = Path(exec_path) / "git-remote-https"
    if helper.display().starts_with("/") and executable_file(helper) {
      return Ok(helper)
    }
  }
  Err(error.failure(
    f"HTTPS transport is unavailable for {WEBKIT_REPOSITORY}. "
    + f"Install a host Git with git-remote-https on PATH to accompany {git}."))
}

## Read and validate the pinned WebKit revision from bootstrap.lock.json.
export proc webkit_revision(root: Path) -> Result[Str, Error] {
  let document = match common.read_json(root / "bootstrap.lock.json") {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"cannot read pinned WebKit revision: {failure.message}")) }
  }
  let fields = match document.require(Map[Any]) {
    Ok(value) => value
    Err(_) => { return Err(error.failure("cannot read pinned WebKit revision: expected an object")) }
  }
  let upstream = match fields.get("upstream")?.require(Map[Any]) {
    Ok(value) => value
    Err(_) => { return Err(error.failure("cannot read pinned WebKit revision: upstream must be an object")) }
  }
  let raw = upstream.get("webkit_revision") ?? null
  let revision = match raw {
    text is Str => text
    else => {
      let shown = json.encode(raw) ?? "null"
      return Err(error.failure(f"invalid pinned WebKit revision: {shown}"))
    }
  }
  if revision.byte_len() != 40 or !rx"^[0-9a-f]+$".matches(revision) {
    return Err(error.failure(f"invalid pinned WebKit revision: {revision}"))
  }
  Ok(revision)
}

## True when `path` is a pristine checkout at `revision`.
export proc valid_checkout(git: Path, path: Path, revision: Str, env: Map[Bytes]) -> Bool {
  let marker = path / ".git" / "buildsys-webkit"
  if !(marker.is_file() ?? false) {
    return false
  }
  if (marker.read_text() ?? "").trim() != revision {
    return false
  }
  let head = match git_command(git, path, ["rev-parse", "HEAD"], env) {
    Ok(value) => value
    Err(_) => { return false }
  }
  let object_name = match git_command(git, path, ["rev-parse", revision + "^{commit}"], env) {
    Ok(value) => value
    Err(_) => { return false }
  }
  let tracked_changes = match git_command(git, path, ["status", "--porcelain=v1", "--untracked-files=no"], env) {
    Ok(value) => value
    Err(_) => { return false }
  }
  head == revision and object_name == revision and tracked_changes == ""
}

## Fetch one pinned commit into a new shallow repository.
export proc fetch_into(git: Path, path: Path, revision: Str, env: Map[Bytes]) -> Result[Unit, Error] {
  path.mkdir()?
  let _ = git_command(git, path, ["init", "-q", "--object-format=sha1"], env)?
  let _ = git_command(git, path, ["remote", "add", "origin", WEBKIT_REPOSITORY], env)?
  let tag = f"refs/tags/autobuild-{revision}"
  let temporary = fs.tempdir_in(path / ".git")?
  defer { let _ = temporary.close() }
  let exec_path = temporary.host_path()?
  let helper = https_helper(git, path, env)?
  let link = exec_path / "git-remote-https"
  fs.symlink(helper, link)?
  var fetch_env = process_lib.environment_set(env, "GIT_EXEC_PATH", exec_path.display())
  fetch_env = process_lib.environment_set(fetch_env, "GIT_ALLOW_PROTOCOL", "https")
  let base = ["fetch", "--depth=1", "--no-tags", "origin"]
  let by_tag = git_command(git, path, base + [tag], fetch_env)
  match by_tag {
    Ok(_) => {}
    Err(tag_error) => {
      let by_commit = git_command(git, path, base + [revision], fetch_env)
      match by_commit {
        Ok(_) => {}
        Err(commit_error) => {
          return Err(error.failure(
            f"cannot shallow-fetch pinned WebKit commit {revision} by tag {tag} or commit:\n"
            + f"{tag_error.message}\n{commit_error.message}"))
        }
      }
    }
  }
  let object_name = git_command(git, path, ["rev-parse", "FETCH_HEAD^{commit}"], env)?
  if object_name != revision {
    return Err(error.failure(f"shallow WebKit fetch verified {object_name}, not pinned {revision}"))
  }
  let _ = git_command(git, path, ["checkout", "-q", "--detach", revision], env)?
  (path / ".git" / "buildsys-webkit").write(revision + "\n")?
  Ok()
}

## Return a pristine shallow checkout whose HEAD is exactly the locked commit.
export proc prepare_webkit(root: Path, triple: Str, git_override: Path? = null) -> Result[Path, Error] {
  let revision = webkit_revision(root)?
  let git = if let chosen = git_override {
    chosen
  } else {
    toolchain_lib.owned_tool_bin(root, "git", triple)? / "git"
  }
  if !(git.is_file() ?? false) {
    return Err(error.failure(f"owned git executable is missing: {git}"))
  }
  let env = git_environment(git)?
  let parent = root / ".work" / "src"
  let destination = parent / f"webkit-{revision}"
  if (destination.exists() ?? false) or (destination.is_symlink() ?? false) {
    if valid_checkout(git, destination, revision, env) {
      return Ok(destination)
    }
    return Err(error.failure(
      f"existing WebKit checkout is not pristine at the pinned commit; refusing to overwrite it: {destination}"))
  }
  parent.mkdir(parents: true)?
  let temporary = fs.tempdir_in(parent)?
  defer { let _ = temporary.close() }
  let checkout = temporary.host_path()? / "checkout"
  fetch_into(git, checkout, revision, env)?
  match checkout.rename(to: destination, overwrite: false) {
    Ok(_) => {}
    Err(failure) => {
      if !valid_checkout(git, destination, revision, env) {
        return Err(error.failure(f"cannot publish WebKit checkout {destination}: {failure.message}"))
      }
    }
  }
  Ok(destination)
}

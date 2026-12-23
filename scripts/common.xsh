##! Shared paths, JSON documents and small filesystem helpers.

use python_json

## The repository root, resolved from the entry script or the current directory.
export proc root() [fs, process, error] -> Result[Path, Error] {
  match process.script_path() {
    Ok(script) => Ok(script.resolve()?.parent())
    Err(_) => fs.cwd()
  }
}

## The repository scratch directory.
export pure work(root: Path) -> Path {
  root / ".work" / "tmp"
}

## Repeat text a fixed number of times.
export pure repeated(text: Str, count: Int) -> Str {
  var output = ""
  for _ in range(count) {
    output += text
  }
  output
}

## The canonical JSON bytes Python's `json.dumps(..., indent=2, sort_keys=True)` writes.
export proc canonical_json(data: Map[Any]) -> Result[Bytes, Error] {
  Ok(bytes.from_text(python_json.render(data)? + "\n"))
}

## Write a JSON document atomically with sorted keys and a trailing newline.
export proc write_json_atomic(path: Path, data: Map[Any]) [fs, error] -> Result[Unit, Error] {
  path.parent().mkdir(parents: true)?
  let payload = canonical_json(data)?
  let staged = fs.temp_sibling(path)?
  defer staged.remove(missing_ok: true)
  staged.write(payload)?
  fs.fsync(staged)?
  staged.rename(to: path, overwrite: true)?
  fs.fsync(path.parent())?
  Ok(())
}

## Write a JSON document only when its bytes change.
export proc write_json_if_changed(path: Path, data: Map[Any]) [fs, error] -> Result[Bool, Error] {
  let payload = canonical_json(data)?
  match try { path.read_bytes()? } {
    Ok(found) if found == payload => { return Ok(false) }
    else => {}
  }
  write_json_atomic(path, data)?
  Ok(true)
}

## Read a JSON document, reporting the path when it cannot be parsed.
export proc read_json(path: Path) -> Result[Any, Error] {
  let text = path.read_text()?
  match json.decode(text) {
    Ok(value) => Ok(value)
    Err(failure) => Err(error.failure(f"invalid manifest {path}: {failure.message}"))
  }
}

## True when `path` is a file after following a final symlink.
export proc is_file(path: Path) -> Bool {
  match fs.stat(path, follow_symlinks: true) {
    Ok(info) => info.kind == "file"
    Err(_) => false
  }
}

## True when `path` is a directory after following a final symlink.
export proc is_dir(path: Path) -> Bool {
  match fs.stat(path, follow_symlinks: true) {
    Ok(info) => info.kind == "dir"
    Err(_) => false
  }
}

## Make `path` executable while preserving its other permission bits.
export proc ensure_executable(path: Path) -> Result[Unit, Error] {
  let mode = fs.stat(path)?.mode.bit_and(0o7777)
  path.chmod(mode.bit_or(0o100))? when mode.bit_and(0o100) == 0
  Ok()
}

## Remove a directory tree or file if it exists, refusing a symlink at the root.
export proc remove_tree(path: Path) -> Result[Unit, Error] {
  if path.is_symlink() ?? false {
    return Err(error.failure(f"refusing to remove symbolic link {path}"))
  }
  if !(path.exists() ?? false) {
    return Ok()
  }
  path.remove(missing_ok: true)?
  Ok()
}

## Drop a leading prefix when present.
export pure drop_prefix(text: Str, prefix: Str) -> Str {
  if text.starts_with(prefix) {
    return text.byte_slice(prefix.byte_len())
  }
  text
}

## Drop a trailing suffix when present.
export pure drop_suffix(text: Str, suffix: Str) -> Str {
  if text.ends_with(suffix) {
    return text.byte_slice(0, length: text.byte_len() - suffix.byte_len())
  }
  text
}

## The path component of an https URL.
export pure url_path(url: Str) -> Str {
  let marker = url.find("://")
  let rest = if let found = marker { url.byte_slice(found + 3) } else { url }
  let slash = rest.find("/")
  let path = if let found = slash { rest.byte_slice(found) } else { "" }
  let without_fragment = path.split(separator: "#", maxsplit: 1)[0]
  without_fragment.split(separator: "?", maxsplit: 1)[0]
}

## Resolve a path that may not exist: symlinks are followed in the part that does.
export proc resolve_loose(input: Path) [fs, error] -> Result[Path, Error] {
  if let Ok(found) = input.resolve() {
    return Ok(found)
  }
  let absolute = path.absolute(input)?
  var pending: List[Str] = []
  var current = absolute
  while true {
    if let Ok(resolved) = current.resolve() {
      var result = resolved
      var index = pending.len()
      while index > 0 {
        index -= 1
        let part = pending[index]
        if part == ".." {
          result = result.parent()
        } else if part != "." and part != "" {
          result = result / part
        }
      }
      return Ok(result)
    }
    let parent = current.parent()
    if parent == current {
      return Ok(absolute)
    }
    pending += [current.name()]
    current = parent
  }
  Ok(absolute)
}

## The file name a URL carries after percent decoding.
export proc input_filename(url: Str) -> Result[Str, Error] {
  let without_fragment = url.split(separator: "#", maxsplit: 1)[0]
  let without_query = without_fragment.split(separator: "?", maxsplit: 1)[0]
  let pieces = without_query.split(separator: "/")
  let raw = pieces[pieces.len() - 1]
  let name = raw.percent_decode()?
  if name == "" or name in [".", ".."] or "/" in name or "\\" in name {
    return Err(error.failure(f"URL has no safe file name: {url}"))
  }
  Ok(name)
}

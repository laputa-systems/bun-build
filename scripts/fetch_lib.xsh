##! Verified acquisition of pinned inputs and owned tools.

use architecture_lib
use common
use locks
use lock_model_lib
use targets
use tool_cache
use tool_install

proc fetch_release(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  tool_install.fetch_release(url, size, dest)
}

## The download cache directory under the repository scratch tree.
export pure downloads_dir(root: Path) -> Path {
  root / ".work" / "downloads"
}

## The verified ready state for one target.
export pure ready_path(root: Path, triple: Str) -> Path {
  root / ".work" / "inputs" / triple / "ready.json"
}

## Where one pinned input is cached.
export proc destination_for(root: Path, item: locks.Input) -> Result[Path, Error] {
  let url = if item.urls.len() > 0 { item.urls[0] } else { "" }
  let filename = common.input_filename(url)?
  Ok(downloads_dir(root) / item.sha256 / filename)
}

## The inputs that apply to one target.
export proc applicable_inputs(items: List[locks.Input], triple: Str) -> List[locks.Input] {
  var selected: List[locks.Input] = []
  for item in items {
    let role = item.role ?? ""
    let target = item.target ?? ""
    if (item.target == null or target == triple) and role not in ["build-tool", "reference"] {
      selected += [item]
    }
  }
  selected
}

## Fetch, verify and record each input.
export proc fetch_input_files(
  root: Path,
  items: List[locks.Input],
  download: locks.Download? = null,
) -> Result[List[Map[Any]], Error] {
  var records: List[Map[Any]] = []
  for item in items {
    lock_model_lib.validate_input_contract(item)?
    let destination = destination_for(root, item)?
    let fetched: Result[Path, Error] = if let fetcher = download {
      locks.fetch_input_with(item, destination, fetcher)
    } else {
      locks.fetch_input(item, destination)
    }
    match fetched {
      Ok(_) => {}
      Err(failure) => { return Err(error.failure(failure.message)) }
    }
    architecture_lib.validate_input_architecture(item, destination)?
    let relative = destination.relative_to(root).display()
    var record: Map[Any] = {}
    record = record.set("name", item.name)
    record = record.set("path", relative)
    record = record.set("sha256", item.sha256)
    record = record.set("size", item.size)
    record = record.set("role", item.role)
    record = record.set("target", item.target)
    records += [record]
  }
  Ok(records)
}

## Install every owned tool pinned in .github/tools.lock.json for one target.
export proc install_owned_tools(root: Path, triple: Str) -> Result[List[Map[Any]], Error] {
  let lock_path = root / ".github" / "tools.lock.json"
  let validated = tool_cache.validated_entries(lock_path)?
  let names = validated.keys() |> sort |> collect()
  let document = match json.decode(lock_path.read_text()?) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"{lock_path}: invalid JSON: {failure.message}")) }
  }
  let root_fields = document.require(Map[Any])?
  let tools_map = root_fields.get("tools")?.require(Map[Any])?
  var records: List[Map[Any]] = []
  for tool in names {
    let entry = tools_map.get(tool)?.require(Map[Any])?
    let assets = entry.get("assets")?.require(Map[Any])?
    if triple not in assets {
      return Err(error.failure(f"{tool}: no asset for target {triple}"))
    }
    let pin = assets.get(triple)?.require(Map[Any])?
    let sha256 = pin.get("sha256")?.require(Str)?
    let size = pin.get("size")?.require(Int)?
    let tag = entry.get("tag")?.require(Str)?
    let bin_dir = match tool_install.install(lock_path, tool, root / ".work" / "tools", triple, fetch_release) {
      Ok(directory) => directory
      Err(failure) => { return Err(error.failure(f"{tool}: {failure.message}")) }
    }
    var record: Map[Any] = {}
    record = record.set("tool", tool)
    record = record.set("path", bin_dir.relative_to(root).display())
    record = record.set("sha256", sha256)
    record = record.set("size", size)
    record = record.set("tag", tag)
    records += [record]
  }
  Ok(records)
}

## Fetch one input set, optionally installing owned tools, then publish its ready state.
export proc fetch_input_set(
  root: Path,
  triple: Str,
  items: List[locks.Input],
  install_tools: Bool = false,
  download: locks.Download? = null,
) -> Result[Map[Any], Error] {
  let records = fetch_input_files(root, items, download)?
  let tool_records = if install_tools { install_owned_tools(root, triple)? } else { [] }
  var ready: Map[Any] = {}
  ready = ready.set("schema_version", 1)
  ready = ready.set("target", triple)
  ready = ready.set("inputs", records)
  ready = ready.set("tools", tool_records)
  lock_model_lib.write_json_atomic(ready_path(root, triple), ready)?
  Ok(ready)
}

## Fetch every applicable input and owned tool for one target.
export proc fetch_target(root: Path, triple: Str) -> Result[Map[Any], Error] {
  let lock = locks.load_sources(root / "sources.lock.json")?
  fetch_input_set(root, triple, applicable_inputs(lock.inputs, triple), install_tools: true)
}

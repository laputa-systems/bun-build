##! Executable architecture checks for target-specific input archives.

use common
use locks

## The executable format and machine code a release target runs.
export type BinaryArch = {format: Str, code: Int}

type ExpectedArch = {format: Str, code: Int}

const ARCHITECTURES: Map[ExpectedArch] = {
  "aarch64-apple-darwin": ExpectedArch(format: "macho", code: 16777228),
  "aarch64-unknown-linux-musl": ExpectedArch(format: "elf", code: 183),
  "x86_64-unknown-linux-musl": ExpectedArch(format: "elf", code: 62),
}

pure bytes_equal(data: Bytes, offset: Int, expected: List[Int]) -> Bool {
  for index in range(expected.len()) {
    if data.byte_at(offset + index) != expected[index] {
      return false
    }
  }
  true
}

pure same_arch(architectures: List[BinaryArch], format: Str, code: Int) -> Bool {
  for arch in architectures {
    if arch.format == format and arch.code == code {
      return true
    }
  }
  false
}

## Identify every executable architecture in the first bytes of a binary.
export proc binary_architectures(data: Bytes) -> Result[List[BinaryArch], Error] {
  if data.len() < 32 {
    return Err(error.failure("executable is too short to identify"))
  }
  if bytes_equal(data, 0, [127, 69, 76, 70]) {
    let class = data.byte_at(4) ?? 0
    let order = data.byte_at(5) ?? 0
    if class != 2 or order != 1 {
      return Err(error.failure("executable is not a 64-bit little-endian ELF"))
    }
    let machine = bytes.unpack_le(data, 2, offset: 18)?
    return Ok([BinaryArch(format: "elf", code: machine)])
  }
  if bytes_equal(data, 0, [207, 250, 237, 254]) {
    let cputype = bytes.unpack_le(data, 4, offset: 4)?
    return Ok([BinaryArch(format: "macho", code: cputype)])
  }
  let fat_64 = bytes_equal(data, 0, [202, 254, 186, 191])
  if fat_64 or bytes_equal(data, 0, [202, 254, 186, 190]) {
    let count = bytes.unpack_be(data, 4, offset: 4)?
    let width = if fat_64 { 32 } else { 20 }
    let needed = 8 + count * width
    if count == 0 or data.len() < needed {
      return Err(error.failure("fat Mach-O header is truncated"))
    }
    var found: List[BinaryArch] = []
    for index in range(count) {
      let cputype = bytes.unpack_be(data, 4, offset: 8 + index * width)?
      if !same_arch(found, "macho", cputype) {
        found += [BinaryArch(format: "macho", code: cputype)]
      }
    }
    return Ok(found)
  }
  Err(error.failure("executable is neither a Mach-O nor a 64-bit ELF"))
}

## The executable file names an input archive must contain.
export proc executable_names(item: locks.Input) -> Result[List[Str], Error] {
  let role = item.role ?? ""
  if role == "bootstrap" {
    return Ok(["bun"])
  }
  if role == "oracle" {
    return Ok(["ninja"])
  }
  if role == "tool" {
    let canonical = if item.name.starts_with("kache-engine-") { "kache-engine" } else { "kache" }
    let url = if item.urls.len() > 0 { item.urls[0] } else { "" }
    let filename = common.input_filename(url)?
    return Ok([canonical, common.drop_suffix(filename, ".tar.xz")])
  }
  if role == "toolchain" and "package" in item.extra {
    let package = match item.extra.get("package") ?? null {
      text is Str => text
      else => ""
    }
    if package == "rustc" or package == "cargo" {
      return Ok([package])
    }
  }
  Ok([])
}

pure archive_format(name: Str) -> archive.Format {
  if name.ends_with(".zip") { .Zip } else { .Tar }
}

pure archive_compression(name: Str) -> archive.Compression {
  if name.ends_with(".zip") { .Plain } else { .Auto }
}

## Read the first 64 bytes of every archive executable matching `names`.
export proc archive_program_bytes(path: Path, names: List[Str]) -> Result[List[Bytes], Error] {
  let format = archive_format(path.name())
  let compression = archive_compression(path.name())
  let entries = match archive.list(path, format, compression: compression) {
    Ok(listing) => listing |> collect()
    Err(failure) => {
      let shape = if format == .Zip { "zip" } else { "tar" }
      return Err(error.failure(f"{path.name()}: not a readable {shape} archive: {failure.message}"))
    }
  }
  var selected: List[Path] = []
  for entry in entries {
    if entry.kind != .File {
      continue
    }
    let leaf = entry.path.name()
    if leaf in names {
      selected += [entry.path]
    }
  }
  if selected.len() == 0 {
    let listed = names.join(separator: ", ")
    return Err(error.failure(f"{path.name()}: no executable named [{listed}]"))
  }
  let work = fs.tempdir_in(path.parent())?
  defer { let _ = work.close() }
  let directory = work.host_path()?
  let extraction = directory / "members"
  match archive.extract(path, extraction, format, compression: compression, members: selected,
                        collision: .Replace, links: .Refuse, special: .Refuse, modes: .Plain) {
    Ok(_) => {}
    Err(failure) => { return Err(error.failure(f"{path.name()}: cannot extract executable members: {failure.message}")) }
  }
  var found: List[Bytes] = []
  for member in selected {
    let content = extraction / member
    match content.read_prefix(64) {
      Ok(data) => { found += [data] }
      Err(failure) => { return Err(error.failure(f"{path.name()}: cannot read {member.display()}: {failure.message}")) }
    }
  }
  Ok(found)
}

## Reject an input archive whose executable lacks the target architecture.
export proc validate_input_architecture(item: locks.Input, path: Path) -> Result[Unit, Error] {
  let names = executable_names(item)?
  let target = item.target
  if target == null or names.len() == 0 {
    return Ok()
  }
  let triple = target ?? ""
  if triple not in ARCHITECTURES {
    return Err(error.failure(f"{item.name}: no architecture expectation for {triple}"))
  }
  let expected = ARCHITECTURES.get(triple)?
  var errors: List[Str] = []
  var actual: List[BinaryArch] = []
  for data in archive_program_bytes(path, names)? {
    match binary_architectures(data) {
      Ok(found) => {
        for arch in found {
          if !same_arch(actual, arch.format, arch.code) {
            actual += [arch]
          }
        }
      }
      Err(failure) => { errors += [failure.message] }
    }
  }
  if same_arch(actual, expected.format, expected.code) {
    return Ok()
  }
  var shown: List[Str] = []
  for arch in actual {
    shown += [f"{arch.format}/{arch.code}"]
  }
  shown = shown |> sort |> collect()
  let actual_text = "[" + shown.join(separator: ", ") + "]"
  let detail = if errors.len() > 0 {
    let unique = errors |> unique-by { |text| text } |> sort |> collect()
    f"; non-binary candidates: [{unique.join(separator: ", ")}]"
  } else {
    ""
  }
  Err(error.failure(
    f"{item.name}: executable architectures {actual_text} lack {triple} {expected.format}/{expected.code}{detail}"))
}

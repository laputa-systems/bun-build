##! Register Alpine's musl C++ runtime with the musl loader on a glibc runner.
##!
##! Upstream's bun-linux-*-musl bootstrap links libstdc++.so.6 and libgcc_s.so.1
##! built for musl, which glibc runners do not ship. The libraries go in musl's
##! search path only, so glibc programs never load them. Remove this when the
##! bootstrap Bun input is retired (roadmap B10) or the fleet provisions musl
##! shared libraries on glibc hosts (stuff STUF-117).

use locks

const ALPINE = "https://dl-cdn.alpinelinux.org/alpine/v3.24/main"
const MUSL_DEFAULT_PATH = ["/lib", "/usr/local/lib", "/usr/lib"]
const LIBRARIES = ["libstdc++.so.6", "libgcc_s.so.1"]

type Pin = {name: Str, size: Int, sha256: Str}

const PINS: Map[List[Pin]] = {
  aarch64: [
    Pin(name: "libgcc-15.2.0-r5.apk", size: 66323,
        sha256: "369aaa6e9d099a737bad6dd3e6c2fe7bb1547ca26d22b94ee0411228f709b403"),
    Pin(name: "libstdc++-15.2.0-r5.apk", size: 908984,
        sha256: "2302e766d4e4926038ec166ecb85837ee884576115236ddb565e3a5fca4a11d7"),
  ],
  x86_64: [
    Pin(name: "libgcc-15.2.0-r5.apk", size: 80348,
        sha256: "393dcd32629f06d7d85409c272d142d0c082772d10b87ef55ee82f47de3be637"),
    Pin(name: "libstdc++-15.2.0-r5.apk", size: 961295,
        sha256: "14c987b556f5385a5db18376e788c75f37d85321b8dc1920d926ea7daac1d6f6"),
  ],
}

proc fail(message: Str) {
  eprint f"musl-runtime: {message}"
  exit 1
}

proc install(arch: Str, runtime: Path) -> Result[Unit, Error] {
  if arch not in PINS {
    return Err(error.failure(f"no musl C++ runtime pinned for {arch}"))
  }
  runtime.mkdir(parents: true)?
  let scratch = fs.tempdir()?
  defer { let _ = scratch.close() }
  let directory = scratch.host_path()?
  var index = 0
  for pin in PINS.get(arch)? {
    let url = f"{ALPINE}/{arch}/{pin.name}"
    var extra: Map[Any] = {}
    let item = locks.Input(
      name: pin.name, version: pin.name, sha256: pin.sha256, urls: [url], size: pin.size,
      role: null, target: null, license: null, purpose: null, extra: extra,
    )
    let fetched = locks.fetch_input(item, directory / pin.name)?
    let extracted = directory / f"apk-{index}"
    match archive.extract(fetched, extracted, .Tar, compression: .Gzip, collision: .Replace,
                          links: .Contained, special: .Refuse, modes: .Plain) {
      Ok(_) => {}
      Err(failure) => { return Err(error.failure(f"cannot extract {pin.name}: {failure.message}")) }
    }
    let library_dir = extracted / "usr" / "lib"
    if library_dir.is_dir() ?? false {
      let _ = fs.copy_tree(library_dir, runtime, parents: true, overwrite: true, follow_symlinks: false)?
    }
    index += 1
  }
  var missing: List[Str] = []
  for name in LIBRARIES {
    if !((runtime / name).exists() ?? false) {
      missing += [name]
    }
  }
  if missing.len() > 0 {
    let listed = missing.join(separator: ", ")
    return Err(error.failure(f"the pinned packages provide no {listed}"))
  }
  Ok(())
}

proc register(arch: Str, runtime: Path) -> Result[Unit, Error] {
  let path_file = Path(f"/etc/ld-musl-{arch}.path")
  var entries = if path_file.exists() ?? false {
    path_file.read_text()?.fields()
  } else {
    MUSL_DEFAULT_PATH
  }
  let shown = runtime.display()
  if shown in entries {
    return Ok()
  }
  entries += [shown]
  let content = entries.join(separator: "\n") + "\n"
  let plan = process.command_argv("sudo", ["sudo", "tee", path_file.display()],
                                  stdin: bytes.from_text(content), stdout: p"/dev/null")
  let status = process.run(plan)?
  let code = if status.signaled() {
    128 + (status.signal_number() ?? 1)
  } else {
    status.exit_code() ?? 1
  }
  if code != 0 {
    return Err(error.failure(f"could not write {path_file}"))
  }
  Ok(())
}

if args.len() != 1 {
  fail("usage: musl_runtime.xsh RUNTIME")
}
let runtime = path.absolute(Path(args[0]))?
let arch = system.uname()?.machine
match install(arch, runtime) {
  Ok(_) => {}
  Err(failure) => { fail(failure.message) }
}
match register(arch, runtime) {
  Ok(_) => {}
  Err(failure) => { fail(failure.message) }
}

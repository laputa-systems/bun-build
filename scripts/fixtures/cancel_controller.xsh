use process_lib

let marker = Path(args[0])
defer process_lib.reraise(marker)

on SIGINT [fs, process, error] {
  process_lib.record_signal(marker, "INT")?
  exit 130
}

on SIGHUP [fs, process, error] {
  process_lib.record_signal(marker, "HUP")?
  exit 129
}

on SIGQUIT [fs, process, error] {
  process_lib.record_signal(marker, "QUIT")?
  exit 131
}

on SIGTERM [fs, process, error] {
  process_lib.record_signal(marker, "TERM")?
  exit 143
}

let plan = process.command_argv("sh", ["sh", "-c", "printf '%s\\n' $$; exec sleep 30"], new_session: true)
let child = spawn plan ?

loop {
  let done = process.wait_timeout([child], 100ms)?
  if let completed = done {
    let status = completed.status
    if status.signaled() {
      exit 128 + (status.signal_number() ?? 0)
    }
    exit status.exit_code() ?? 1
  }
}

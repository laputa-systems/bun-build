const footer = "Maintained by Joshua Li: https://github.com/laputa-systems/bun-build\n";
const help = Bun.spawnSync([process.execPath, "--help"]);
if (help.stdout.toString().split(footer).length !== 2) throw new Error("bun --help must print the maintainer footer once");

for (const flag of ["--version", "--revision"]) {
  const piped = Bun.spawnSync([process.execPath, flag]).stdout.toString();
  const decoder = new TextDecoder();
  let shown = "";
  const { promise: complete, resolve } = Promise.withResolvers<void>();
  const child = Bun.spawn([process.execPath, flag], {
    terminal: {
      cols: 200,
      rows: 24,
      data(_terminal, chunk) {
        shown += decoder.decode(chunk, { stream: true });
        if (shown.includes("owned-tools.md")) resolve();
      },
    },
  });
  await child.exited;
  await Promise.race([complete, Bun.sleep(5000)]);
  child.terminal!.close();
  if (!shown.replaceAll("\r\n", "\n").startsWith(piped + footer)) throw new Error(`bun ${flag} on a terminal printed ${shown}`);
}
console.log("maintainer ok");

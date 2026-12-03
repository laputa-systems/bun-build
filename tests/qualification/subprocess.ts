const result = Bun.spawnSync(["sh", "-c", "printf subprocess"]);
const child = Bun.spawn([process.execPath, "-e", "console.log('child')"], { stdout: "pipe" });
const output = (await new Response(child.stdout).text()).trim();
console.log(`${result.stdout.toString()} ${output} ${await child.exited}`);

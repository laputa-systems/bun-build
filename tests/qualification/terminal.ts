const { promise: line, resolve } = Promise.withResolvers<string>();
const decoder = new TextDecoder();
let output = "";
const script = "const { isTTY, columns, rows } = process.stdout; console.log(`${isTTY ? 'tty' : 'pipe'} ${columns}x${rows}`)";
const child = Bun.spawn([process.execPath, "-e", script], {
  terminal: {
    cols: 80,
    rows: 24,
    data(_terminal, chunk) {
      output += decoder.decode(chunk, { stream: true });
      if (output.includes("\n")) resolve(output.trim());
    },
  },
});
console.log(`terminal ${await line}`);
await child.exited;
child.terminal?.close();

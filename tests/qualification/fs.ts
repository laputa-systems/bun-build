import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const dir = mkdtempSync(join(process.env.QUALIFY_TMPDIR ?? ".", "fs-"));
writeFileSync(join(dir, "a.txt"), "fs");
await Bun.write(join(dir, "b.txt"), " ok");
console.log(readFileSync(join(dir, "a.txt"), "utf8") + (await Bun.file(join(dir, "b.txt")).text()));
rmSync(dir, { recursive: true });

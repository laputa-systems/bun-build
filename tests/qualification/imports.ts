import { esm } from "./lib/esm.ts";
const { cjs } = require("./lib/cjs.cjs");
const { default: data } = await import("./lib/data.json", { with: { type: "json" } });
console.log(`imports ${esm()} ${cjs()} ${data.value}`);

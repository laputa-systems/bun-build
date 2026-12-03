import { lookup } from "node:dns/promises";
const { address } = await lookup("localhost", { family: 4 });
console.log(`dns ${address}`);

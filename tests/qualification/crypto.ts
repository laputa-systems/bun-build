import { createHash } from "node:crypto";
const digest = createHash("sha256").update("bun").digest("hex");
const pair = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, false, ["sign", "verify"]);
const data = new TextEncoder().encode("bun");
const signature = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, pair.privateKey, data);
const verified = await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, pair.publicKey, signature, data);
const ok = digest === "08d1082cc8d85a0833da8815ff1574675c415760e0aff7fb4e32de6de27faf86" && verified && crypto.randomUUID().length === 36;
console.log(`crypto ${ok ? "ok" : "broken"}`);

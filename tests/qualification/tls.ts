const dir = import.meta.dir;
const cert = await Bun.file(`${dir}/tls/cert.pem`).text();
const key = await Bun.file(`${dir}/tls/key.pem`).text();
const server = Bun.serve({ port: 0, hostname: "127.0.0.1", tls: { cert, key }, fetch: () => new Response("tls ok") });
const response = await fetch(`https://localhost:${server.port}/`, { tls: { ca: cert } });
console.log(await response.text());
server.stop(true);

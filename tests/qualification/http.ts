const server = Bun.serve({ port: 0, hostname: "127.0.0.1", fetch: () => new Response("http ok") });
const response = await fetch(`http://127.0.0.1:${server.port}/`);
console.log(await response.text());
server.stop(true);

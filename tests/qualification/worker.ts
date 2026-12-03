const worker = new Worker(new URL("./lib/worker-child.ts", import.meta.url).href);
worker.postMessage(21);
worker.onmessage = event => {
  console.log(`worker ${event.data}`);
  worker.terminate();
};

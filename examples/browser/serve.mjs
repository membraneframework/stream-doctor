// Serves index.html, the built browser SDK, the HLS stream and the daemon on one
// origin, so the page needs no CORS headers:
//
//   /           index.html
//   /sdk/*      sdks/ts/dist (`npm run build` in sdks/ts)
//   /wasm/*     sdks/ts/wasm (`npm run build:wasm` in sdks/ts)
//   /hls/*      HLS_URL, default http://127.0.0.1:8123/ (examples/infra.sh)
//   /daemon/*   DAEMON_URL, default http://127.0.0.1:4040/
//
// Run with `node examples/browser/serve.mjs`, then open http://127.0.0.1:8080/?viewer=<id>.

import fs from "node:fs/promises";
import http from "node:http";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const SDK = path.resolve(HERE, "../../sdks/ts");
const PORT = Number(process.env.PORT ?? 8080);
const PROXIES = {
  "/hls/": process.env.HLS_URL ?? "http://127.0.0.1:8123/",
  "/daemon/": process.env.DAEMON_URL ?? "http://127.0.0.1:4040/",
};
const STATIC = { "/sdk/": path.join(SDK, "dist"), "/wasm/": path.join(SDK, "wasm") };
const CONTENT_TYPES = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".wasm": "application/wasm",
};

async function serveFile(res, file) {
  try {
    const body = await fs.readFile(file);
    res.writeHead(200, { "content-type": CONTENT_TYPES[path.extname(file)] ?? "text/plain" });
    res.end(body);
  } catch {
    notFound(res);
  }
}

async function proxy(req, res, target) {
  const chunks = [];
  for await (const chunk of req) chunks.push(chunk);
  try {
    const upstream = await fetch(target, {
      method: req.method,
      headers: chunks.length ? { "content-type": req.headers["content-type"] } : undefined,
      body: chunks.length ? Buffer.concat(chunks) : undefined,
    });
    res.writeHead(upstream.status, {
      "content-type": upstream.headers.get("content-type") ?? "application/octet-stream",
    });
    res.end(Buffer.from(await upstream.arrayBuffer()));
  } catch (e) {
    res.writeHead(502, { "content-type": "text/plain" });
    res.end(`cannot reach ${target}: ${e.message}\n`);
  }
}

function notFound(res) {
  res.writeHead(404, { "content-type": "text/plain" });
  res.end("not found\n");
}

http
  .createServer((req, res) => {
    const { pathname, search } = new URL(req.url, "http://localhost");
    if (pathname === "/") return serveFile(res, path.join(HERE, "index.html"));
    for (const [prefix, upstream] of Object.entries(PROXIES)) {
      if (pathname.startsWith(prefix)) {
        return proxy(req, res, new URL(pathname.slice(prefix.length) + search, upstream));
      }
    }
    for (const [prefix, dir] of Object.entries(STATIC)) {
      const file = path.join(dir, decodeURIComponent(pathname.slice(prefix.length)));
      if (pathname.startsWith(prefix) && file.startsWith(dir + path.sep)) {
        return serveFile(res, file);
      }
    }
    notFound(res);
  })
  .listen(PORT, "127.0.0.1", () => console.log(`http://127.0.0.1:${PORT}/?viewer=<id>`));

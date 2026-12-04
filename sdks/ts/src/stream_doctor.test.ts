import { test, after, before } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import http, { type IncomingMessage } from "node:http";
import os from "node:os";
import path from "node:path";
import type { AddressInfo } from "node:net";

import { session } from "./stream_doctor.ts";

// A stand-in for the Elixir server: the streamer goes live on the third poll.
let streamerPolls = 0;
const viewers = new Map<string, object>();
let requests: { method?: string; path?: string; body: unknown }[] = [];

// Both gap shapes and a repeat run, so the tuple types are exercised rather than assumed.
const frames = {
  video: {
    reordered: { count: 1, max_depth: 2, permutations: [[13, 11, 12, 14]] },
    missing: { count: 8, gaps: [[3, 9], [20]] },
    duplicated: { count: 2, repeats: [[5, 2]] },
  },
  audio: {
    reordered: { count: 0, max_depth: null, permutations: [] },
    missing: { count: 1, gaps: [[12]] },
    duplicated: { count: 0, repeats: [] },
  },
};

const routes: Record<string, (body: any) => object> = {
  "GET /status": () => ({ streamer: null, viewers: [] }),
  "POST /streamer": () => {
    streamerPolls = 0;
    return { status: "starting" };
  },
  "GET /streamer": () => ({
    status: streamerPolls++ >= 2 ? "running" : "starting",
    live: streamerPolls > 2,
  }),
  "DELETE /streamer": () => ({ status: "stopped" }),
  "POST /viewers": ({ hls_url, playlist_timeout_ms }) => {
    const id = `v${viewers.size + 1}`;
    viewers.set(id, {
      id,
      hls_url,
      playlist_timeout_ms,
      status: "ended",
      metrics: {
        av_drift: { drift_ms: 12 },
        time_to_first_frame: { status: "measured", ms: 1_800 },
        frames,
        availability_latency: { status: "measured", ms: 2_400, latest_samples: [2_400, 2_380] },
      },
      playlist: {
        variants: [
          {
            id: 0,
            uri: hls_url,
            bandwidth: 2_340_800,
            resolution: { width: 1280, height: 720 },
            codecs: "avc1.640020,mp4a.40.2",
            tracks: [
              { type: "video", codec: "h264", profile: "high", level: "3.2" },
              { type: "audio", codec: "aac", profile: "LC", level: null },
            ],
          },
        ],
        error: null,
      },
    });
    return { id };
  },
};

const server = http.createServer((req, res) => {
  let body = "";
  const { method, url } = req as IncomingMessage & { url: string };
  req.on("data", (chunk) => (body += chunk));
  req.on("end", () => {
    const json = body ? JSON.parse(body) : null;
    requests.push({ method, path: url, body: json });
    const viewer = url.match(/^\/viewers\/(\w+)$/);
    let payload: object | undefined;
    if (viewer && method === "GET") payload = viewers.get(viewer[1]);
    else if (viewer && method === "DELETE") {
      payload = viewers.get(viewer[1]);
      viewers.delete(viewer[1]);
    } else payload = routes[`${method} ${url}`]?.(json);
    if (!payload) {
      res.writeHead(404).end("no such route");
      return;
    }
    res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify(payload));
  });
});

let url: string;
before(async () => {
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  url = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
});
after(() => {
  server.closeAllConnections();
  server.close();
});

test("session connects to a running daemon without spawning anything", async () => {
  const s = await session({ daemonUrl: url });
  assert.equal(s.child, null);
  assert.deepEqual(await s.status(), { streamer: null, viewers: [] });
  await s.close();
});

test("session fails fast when nothing listens at the given daemonUrl", async () => {
  await assert.rejects(session({ daemonUrl: "http://127.0.0.1:1" }), /cannot reach/);
});

test("session refuses to combine daemonUrl with binary or port", async () => {
  await assert.rejects(session({ daemonUrl: url, binary: "/x" }), /cannot be combined/);
  await assert.rejects(session({ daemonUrl: url, port: 1 }), /cannot be combined/);
});

test("session refuses to spawn a binary that does not exist", async () => {
  await assert.rejects(
    session({ binary: "/nonexistent/stream_doctor" }),
    /not found, build it with/
  );
});

test("session spawns the binary on the requested port and stops it on close", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "stream_doctor_test_"));
  const fake = path.join(dir, "fake_daemon");
  fs.writeFileSync(
    fake,
    `#!/bin/sh\nexec ${process.execPath} -e 'require("node:http").createServer((_, res) => res.end("{\\"streamer\\":null,\\"viewers\\":[]}")).listen(process.env.PORT)'\n`,
    { mode: 0o755 }
  );
  const port = 40_000 + Math.floor(Math.random() * 10_000);
  const s = await session({ binary: fake, port });
  assert.equal(s.daemonUrl, `http://localhost:${port}`);
  assert.deepEqual(await s.status(), { streamer: null, viewers: [] });
  await s.close();
  await assert.rejects(s.status(), /cannot reach/);
});

test("publish posts the input and waitUntilLive polls until frames flow", async () => {
  requests = [];
  const s = await session({ daemonUrl: url });
  const streamer = s.publish("rtmp://host/app/key", { file: "clip.mp4" });
  const live = await streamer.waitUntilLive({ intervalMs: 1 });
  assert.equal(live.live, true);
  assert.deepEqual(requests[1], {
    method: "POST",
    path: "/streamer",
    body: { input: { file: "clip.mp4" }, rtmp_url: "rtmp://host/app/key" },
  });
  assert.equal(requests.filter((r) => r.method === "GET" && r.path === "/streamer").length, 3);
  assert.deepEqual(await streamer.stop(), { status: "stopped" });
});

test("publish sends a synthetic source as an object", async () => {
  requests = [];
  const s = await session({ daemonUrl: url });
  s.publish("rtmp://host/app/key", { synthetic: { video: { width: 320, fps: 10 } } });
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.deepEqual(requests[1], {
    method: "POST",
    path: "/streamer",
    body: {
      input: { synthetic: { video: { width: 320, fps: 10 } } },
      rtmp_url: "rtmp://host/app/key",
    },
  });
});

test("waitUntilLive reports a streamer that failed before going live", async () => {
  const s = await session({ daemonUrl: url });
  routes["GET /streamer"] = () => ({ status: "failed", live: false, error: "boom" });
  const streamer = s.publish("rtmp://host/app/key", { file: "clip.mp4" });
  await assert.rejects(streamer.waitUntilLive({ intervalMs: 1 }), /streamer failed.*: boom/);
});

test("watch creates a viewer whose metrics and stop go through the API", async () => {
  const s = await session({ daemonUrl: url });
  const viewer = await s.watch("http://cdn/index.m3u8");
  assert.equal(viewer.id, "v1");
  assert.deepEqual(await viewer.metrics(), {
    av_drift: { drift_ms: 12 },
    time_to_first_frame: { status: "measured", ms: 1_800 },
    frames,
    availability_latency: { status: "measured", ms: 2_400, latest_samples: [2_400, 2_380] },
  } as object);
  const done = await viewer.waitUntilDone({ intervalMs: 1 });
  assert.equal(done.hls_url, "http://cdn/index.m3u8");
  assert.deepEqual(await viewer.stop(), {
    av_drift: { drift_ms: 12 },
    time_to_first_frame: { status: "measured", ms: 1_800 },
    frames,
    availability_latency: { status: "measured", ms: 2_400, latest_samples: [2_400, 2_380] },
  });
  await assert.rejects(viewer.status(), /HTTP 404/);
});

test("watch passes the playlist timeout on, and leaves it out when not given", async () => {
  const s = await session({ daemonUrl: url });
  const patient = await s.watch("http://cdn/index.m3u8", { playlistTimeoutMs: 600_000 });
  const plain = await s.watch("http://cdn/index.m3u8");

  const timeout = (id: string) =>
    (viewers.get(id) as { playlist_timeout_ms?: number }).playlist_timeout_ms;

  assert.equal(timeout(patient.id), 600_000);
  assert.equal(timeout(plain.id), undefined);
});

test("a viewer reports what the playlist declares about the stream", async () => {
  const s = await session({ daemonUrl: url });
  const viewer = await s.watch("http://cdn/index.m3u8");
  const { playlist } = await viewer.status();

  assert.equal(playlist?.error, null);
  const [variant] = playlist!.variants;
  assert.deepEqual(variant.resolution, { width: 1280, height: 720 });
  assert.deepEqual(variant.tracks, [
    { type: "video", codec: "h264", profile: "high", level: "3.2" },
    { type: "audio", codec: "aac", profile: "LC", level: null },
  ]);
});

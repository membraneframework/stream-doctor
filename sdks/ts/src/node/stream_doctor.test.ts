import { test, after, before } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import http, { type IncomingMessage } from "node:http";
import os from "node:os";
import path from "node:path";
import type { AddressInfo } from "node:net";

import { session, writeMarkedFile } from "./stream_doctor.ts";

// A stand-in for the Elixir server: the streamer goes live on the third poll.
let streamerPolls = 0;
const viewers = new Map<string, object>();
let requests: { method?: string; path?: string; body: unknown }[] = [];
const clip = Buffer.from([0, 0, 0, 24, 102, 116, 121, 112]);
const clipPath = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "stream-doctor-")), "clip.mp4");
fs.writeFileSync(clipPath, clip);

const desync = {
  status: "measured",
  video_frame_duration_ms: 33,
  audio_ahead_ms: { min: -14, median: -12, max: -10, avg: -12, std_dev: 1.6, recent: [-12, -10] },
};

const availabilityLatency = {
  status: "measured",
  latency_ms: {
    min: 2_380,
    median: 2_400,
    max: 2_400,
    avg: 2_390,
    std_dev: 10,
    recent: [2_400, 2_380],
  },
};

const frameSequence = {
  status: "measured",
  method: "markers",
  video: {
    reordered: {
      total_count: 1,
      max_depth: 2,
      events: [{ frames: [13, 11, 12, 14], depth: 2 }],
    },
    missing: {
      total_count: 8,
      max_in_a_row: 7,
      events: [
        { frame: 3, count: 7 },
        { frame: 20, count: 1 },
      ],
    },
    duplicated: { total_count: 2, max_repeated: 2, events: [{ frame: 5, count: 2 }] },
  },
  audio: {
    reordered: { total_count: 0, max_depth: 0, events: [] },
    missing: { total_count: 1, max_in_a_row: 1, events: [{ frame: 12, count: 1 }] },
    duplicated: { total_count: 0, max_repeated: 0, events: [] },
  },
};

const routes: Record<string, (body: any) => object> = {
  "POST /files": () => ({ marked: true }),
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
  "POST /viewers": ({ hls_url }) => {
    const id = `v${viewers.size + 1}`;
    viewers.set(id, {
      id,
      hls_url,
      status: "ended",
      metrics: {
        stream_desync: desync,
        time_to_first_frame: { status: "measured", value_ms: 1_800 },
        frame_sequence: frameSequence,
        availability_latency: availabilityLatency,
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
  const chunks: Buffer[] = [];
  const { method, url } = req as IncomingMessage & { url: string };
  req.on("data", (chunk) => chunks.push(chunk));
  req.on("end", async () => {
    const buffer = Buffer.concat(chunks);
    const type = req.headers["content-type"] ?? "";
    let json = null;
    if (type.startsWith("multipart/form-data")) {
      const form = await new Response(buffer, { headers: { "content-type": type } }).formData();
      const file = form.get("file") as File;
      json = {
        ...Object.fromEntries([...form].filter(([key]) => key !== "file")),
        input: JSON.parse(form.get("input") as string),
        file: { name: file.name, bytes: Buffer.from(await file.arrayBuffer()) },
      };
    } else if (buffer.length) json = JSON.parse(buffer.toString());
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
  fs.rmSync(path.dirname(clipPath), { recursive: true });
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

test("startStreamer posts the input and waitUntilLive polls until frames flow", async () => {
  requests = [];
  const s = await session({ daemonUrl: url });
  const streamer = s.startStreamer("rtmp://host/app/key", { file: clipPath });
  const live = await streamer.waitUntilLive({ intervalMs: 1 });
  assert.equal(live.live, true);
  assert.deepEqual(requests[1], {
    method: "POST",
    path: "/streamer",
    body: {
      input: { file: "clip.mp4" },
      rtmp_url: "rtmp://host/app/key",
      file: { name: "clip.mp4", bytes: clip },
    },
  });
  assert.equal(requests.filter((r) => r.method === "GET" && r.path === "/streamer").length, 3);
  assert.deepEqual(await streamer.stop(), { status: "stopped" });
});

test("startStreamer sends a synthetic input as an object", async () => {
  requests = [];
  const s = await session({ daemonUrl: url });
  s.startStreamer("rtmp://host/app/key", { synthetic: { video: { width: 320, fps: 10 } } });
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

test("startStreamer rejects when the file to upload does not exist", async () => {
  const s = await session({ daemonUrl: url });
  const streamer = s.startStreamer("rtmp://host/app/key", { file: "/nonexistent/clip.mp4" });
  await assert.rejects(streamer.waitUntilLive({ intervalMs: 1 }));
});

test("waitUntilLive reports a streamer that failed before going live", async () => {
  const s = await session({ daemonUrl: url });
  routes["GET /streamer"] = () => ({ status: "failed", live: false, error: "boom" });
  const streamer = s.startStreamer("rtmp://host/app/key", { file: clipPath });
  await assert.rejects(streamer.waitUntilLive({ intervalMs: 1 }), /streamer failed.*: boom/);
});

test("addViewer creates a viewer whose metrics and stop go through the API", async () => {
  const s = await session({ daemonUrl: url });
  const viewer = await s.addViewer("http://cdn/index.m3u8");
  assert.equal(viewer.id, "v1");
  assert.deepEqual(await viewer.metrics(), {
    stream_desync: desync,
    time_to_first_frame: { status: "measured", value_ms: 1_800 },
    frame_sequence: frameSequence,
    availability_latency: availabilityLatency,
  } as object);
  const done = await viewer.waitUntilDone({ intervalMs: 1 });
  assert.equal(done.hls_url, "http://cdn/index.m3u8");
  assert.deepEqual(await viewer.stop(), {
    stream_desync: desync,
    time_to_first_frame: { status: "measured", value_ms: 1_800 },
    frame_sequence: frameSequence,
    availability_latency: availabilityLatency,
  });
  await assert.rejects(viewer.status(), /HTTP 404/);
});

test("addViewer tells the daemon when the stream is published by someone else", async () => {
  const s = await session({ daemonUrl: url });
  requests = [];
  await s.addViewer("http://cdn/index.m3u8", { externalStreamer: true });
  assert.deepEqual(requests[0].body, {
    hls_url: "http://cdn/index.m3u8",
    external_streamer: true,
  });
});

test("a viewer reports what the playlist declares about the stream", async () => {
  const s = await session({ daemonUrl: url });
  const viewer = await s.addViewer("http://cdn/index.m3u8");
  const { playlist } = await viewer.status();

  assert.equal(playlist?.error, null);
  const [variant] = playlist!.variants;
  assert.deepEqual(variant.resolution, { width: 1280, height: 720 });
  assert.deepEqual(variant.tracks, [
    { type: "video", codec: "h264", profile: "high", level: "3.2" },
    { type: "audio", codec: "aac", profile: "LC", level: null },
  ]);
});

test("writeMarkedFile posts the settings and writes the daemon's response to the path", async () => {
  requests = [];
  const marked = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "stream-doctor-")), "marked.mp4");
  await writeMarkedFile(
    marked,
    { synthetic: { duration: 10, video: { width: 320 } } },
    { daemonUrl: url }
  );
  assert.deepEqual(requests[1], {
    method: "POST",
    path: "/files",
    body: { input: { synthetic: { duration: 10, video: { width: 320 } } } },
  });
  assert.equal(fs.readFileSync(marked, "utf8"), JSON.stringify({ marked: true }));
});

test("attachPlayer reports the frames a page shows and serves it the browser SDK", async () => {
  const s = await session({ daemonUrl: url });
  const viewer = await s.addViewer("http://host/index.m3u8");
  routes[`POST /viewers/${viewer.id}/player_marker`] = () => ({});
  const exposed: Record<string, (...args: any[]) => unknown> = {};
  let served = "";
  const page = {
    exposeFunction: async (name: string, callback: (...args: any[]) => unknown) => {
      exposed[name] = callback;
    },
    route: async (_url: string, handler: (route: any) => unknown) =>
      handler({
        request: () => ({
          url: () => "http://player/__stream_doctor__/src/browser/player_markers.ts",
        }),
        fulfill: ({ path }: { path: string }) => (served = path),
      }),
  };
  await viewer.attachPlayer({ page: () => page, evaluate: async () => {} });

  requests = [];
  await exposed.streamDoctorMarker("video", 7, 233.3, 1000);
  assert.deepEqual(requests[0], {
    method: "POST",
    path: `/viewers/${viewer.id}/player_marker`,
    body: { track: "video", number: 7, media_time_ms: 233.3, at_ms: 1000 },
  });
  assert.ok(fs.existsSync(served));
});

test("writeMarkedFile uploads the file of a file input", async () => {
  requests = [];
  const marked = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "stream-doctor-")), "marked.mp4");
  await writeMarkedFile(marked, { file: clipPath }, { daemonUrl: url });
  assert.deepEqual(requests[1], {
    method: "POST",
    path: "/files",
    body: { input: { file: "clip.mp4" }, file: { name: "clip.mp4", bytes: clip } },
  });
});

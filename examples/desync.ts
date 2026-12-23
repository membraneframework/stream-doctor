import assert from "node:assert/strict";
import { after, test } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import { session } from "stream-doctor";

const RTMP_URL = "rtmp://127.0.0.1:1935/live/test";
const HLS_URL = "http://127.0.0.1:8123/index.m3u8";
const MAX_DESYNC_MS = 50;
const SECONDS = 20;

const doctor = await session();
after(() => doctor.close());

test(`audio stays within ${MAX_DESYNC_MS} ms of video`, async () => {
  const viewer = await doctor.addViewer(HLS_URL);
  const streamer = doctor.startStreamer(RTMP_URL, { synthetic: {} });
  await streamer.waitUntilLive();

  for (let i = 0; i < SECONDS; i++) {
    await sleep(1000);
    const latest = (await viewer.metrics()).stream_desync?.audio_ahead_ms?.recent.at(
      -1,
    );
    console.log(`Audio ahead of video: ${latest ?? "?"} ms`);
  }

  await streamer.stop();
  const { stream_desync: desync } = await viewer.stop();
  assert.equal(desync?.status, "measured");
  assert.ok(
    Math.abs(desync.audio_ahead_ms!.median) < MAX_DESYNC_MS,
    `audio is ${desync.audio_ahead_ms!.median} ms ahead of video`,
  );
});

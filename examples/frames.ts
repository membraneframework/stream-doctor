import assert from "node:assert/strict";
import { after, test } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import { session } from "stream-doctor";

const RTMP_URL = "rtmp://127.0.0.1:1935/live/test";
const HLS_URL = "http://127.0.0.1:8123/index.m3u8";
const SECONDS = 20;

const doctor = await session();
after(() => doctor.close());

test("no video frames are missing", async () => {
  const viewer = await doctor.addViewer(HLS_URL);
  const streamer = doctor.startStreamer(RTMP_URL, { synthetic: {} });
  await streamer.waitUntilLive();

  for (let i = 0; i < SECONDS; i++) {
    await sleep(1000);
    const video = (await viewer.metrics()).frame_sequence?.video;
    console.log(
      `Video frames: ${video?.missing.total_count ?? "?"} missing, ` +
        `${video?.duplicated.total_count ?? "?"} duplicated, ` +
        `${video?.reordered.total_count ?? "?"} reordered`,
    );
  }

  await streamer.stop();
  const metrics = await viewer.stop();
  assert.equal(metrics.frame_sequence?.status, "measured");
  assert.equal(metrics.frame_sequence?.video.missing.total_count, 0);
});

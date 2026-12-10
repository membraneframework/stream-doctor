import { session, type Streamer, type Viewer } from "stream-doctor";

const RTMP_URL = "rtmp://127.0.0.1:1935/live/test";
const HLS_URL = "http://127.0.0.1:8123/index.m3u8";
const MAX_DESYNC_MS = 50;
const SAMPLES = 40;
const SAMPLE_INTERVAL_MS = 1000;

const file = process.argv[2] ?? "test.mp4";

const sleep = (ms: number): Promise<void> =>
  new Promise((resolve) => setTimeout(resolve, ms));

console.log("Starting the Stream Doctor daemon...");
const doctor = await session();

let streamer: Streamer | undefined;
let viewer: Viewer | undefined;

try {
  console.log(`Publishing ${file} to ${RTMP_URL}...`);
  streamer = doctor.startStreamer(RTMP_URL, { file });
  await streamer.waitUntilLive();
  console.log("Stream is live.");

  console.log(`Watching ${HLS_URL}...`);
  viewer = await doctor.addViewer(HLS_URL);

  let aheadMs = null;
  for (let i = 0; i < SAMPLES; i++) {
    await sleep(SAMPLE_INTERVAL_MS);
    const desync = (await viewer.metrics()).desync;
    aheadMs = desync?.audio_ahead_ms ?? null;
    const latest = desync?.recent_samples_ms.at(-1);
    console.log(
      latest === undefined
        ? "Audio ahead of video: not measured yet"
        : `Audio ahead of video: ${latest} ms`,
    );
  }

  const pass =
    aheadMs !== null &&
    aheadMs.max < MAX_DESYNC_MS &&
    aheadMs.min > -MAX_DESYNC_MS;
  if (aheadMs === null) {
    console.log("FAIL: desync was never measured");
  } else {
    console.log(
      pass
        ? `PASS: audio stays within ${MAX_DESYNC_MS} ms of video`
        : `FAIL: audio strays over ${MAX_DESYNC_MS} ms from video`,
    );
  }
  process.exitCode = pass ? 0 : 1;
} finally {
  await viewer?.stop();
  await streamer?.stop();
  await doctor.close();
}

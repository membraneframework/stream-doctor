import { session, type Streamer, type Viewer } from "stream-doctor";

const RTMP_URL = "rtmp://127.0.0.1:1935/live/test";
const HLS_URL = "http://127.0.0.1:8123/index.m3u8";
const SAMPLES = 20;
const SAMPLE_INTERVAL_MS = 1000;

const sleep = (ms: number): Promise<void> =>
  new Promise((resolve) => setTimeout(resolve, ms));

console.log("Starting the Stream Doctor daemon...");
const doctor = await session();

let streamer: Streamer | undefined;
let viewer: Viewer | undefined;

try {
  console.log(`Watching ${HLS_URL}...`);
  viewer = await doctor.watch(HLS_URL);

  console.log(`Publishing a synthetic stream to ${RTMP_URL}...`);
  streamer = doctor.publish(RTMP_URL, { synthetic: {} });
  await streamer.waitUntilLive();
  console.log("Stream is live.");

  let missing = null;
  for (let i = 0; i < SAMPLES; i++) {
    await sleep(SAMPLE_INTERVAL_MS);
    const video = (await viewer.metrics()).frames?.video;
    missing = video?.missing.count ?? null;
    console.log(
      missing === null
        ? "Video frames: not measured yet"
        : `Video frames: ${missing} missing, ${video?.duplicated.count} duplicated, ${video?.reordered.count} reordered`,
    );
  }

  const pass = missing === 0;
  console.log(
    pass
      ? "PASS: no video frames are missing"
      : `FAIL: expected 0 missing video frames, received ${missing}`,
  );
  process.exitCode = pass ? 0 : 1;
} finally {
  await viewer?.stop();
  await streamer?.stop();
  await doctor.close();
}

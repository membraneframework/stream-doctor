import path from "node:path";
import { fileURLToPath } from "node:url";
import { chromium } from "playwright";
import { session } from "stream-doctor";

const RTMP_URL = "rtmp://127.0.0.1:1935/live/test";
const HLS_URL = "http://127.0.0.1:8123/index.m3u8";
const PLAYER_URL = "http://127.0.0.1:8123/player.html";
const PLAYER = `<video muted autoplay></video>
<script type="module">
  import Hls from "https://cdn.jsdelivr.net/npm/hls.js@1/dist/hls.mjs";
  const hls = new Hls();
  hls.loadSource("${HLS_URL}");
  hls.attachMedia(document.querySelector("video"));
</script>`;
const MEASURE_MS = 30_000;

const sleep = (ms: number): Promise<void> =>
  new Promise((resolve) => setTimeout(resolve, ms));

const sdk = path.resolve(
  path.dirname(fileURLToPath(import.meta.resolve("stream-doctor/browser"))),
  "..",
);

const doctor = await session();
const viewer = await doctor.addViewer(HLS_URL);
const streamer = doctor.startStreamer(RTMP_URL, { synthetic: {} });
// Chromium ships without H.264, so this needs Google Chrome.
const browser = await chromium.launch({ channel: "chrome" });

try {
  await streamer.waitUntilLive();
  while ((await viewer.status()).status === "waiting_for_playlist") {
    await sleep(250);
  }

  const page = await browser.newPage();
  await page.exposeFunction("reportFrame", (frame: number, atMs: number) =>
    viewer.playerFrame(frame, atMs),
  );
  await page.route(PLAYER_URL, (route) =>
    route.fulfill({ contentType: "text/html", body: PLAYER }),
  );
  await page.route("**/stream-doctor/**", (route) => {
    const file = new URL(route.request().url()).pathname.split(
      "/stream-doctor/",
    )[1];
    return route.fulfill({ path: path.join(sdk, file) });
  });

  await page.goto(PLAYER_URL);
  await page.locator("video").evaluate(async (video) => {
    const { watch } = await import("/stream-doctor/dist/browser.js");
    watch(video, reportFrame);
  });

  await sleep(MEASURE_MS);
  console.log((await viewer.metrics()).player_latency);
} finally {
  await browser.close();
  await viewer.stop();
  await streamer.stop();
  await doctor.close();
}

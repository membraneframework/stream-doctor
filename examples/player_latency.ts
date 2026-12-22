import { chromium } from "playwright";
import { session } from "stream-doctor";

const RTMP_URL = "rtmp://127.0.0.1:1935/live/test";
const HLS_URL = "http://127.0.0.1:8123/index.m3u8";
const PLAYER_URL = "http://127.0.0.1:8123/player.html";
const MEASURE_MS = 30_000;

const sleep = (ms: number): Promise<void> =>
  new Promise((resolve) => setTimeout(resolve, ms));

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
  await page.goto(PLAYER_URL);
  await viewer.attachPlayer(page.locator("video"));

  await sleep(MEASURE_MS);
  console.log((await viewer.metrics()).player_latency);
} finally {
  await browser.close();
  await viewer.stop();
  await streamer.stop();
  await doctor.close();
}

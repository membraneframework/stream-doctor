import init, {
  barTopRow,
  decodeRgbaBar,
  ToneReader,
} from "../../wasm/stream_doctor_native_wasm.js";

type OnMarkerPlayed = (
  track: "video" | "audio",
  number: number,
  mediaTimeMs: number,
  atMs?: number
) => Promise<void>;

function watchVideo(video: HTMLVideoElement, onMarkerPlayed: OnMarkerPlayed) {
  const canvas = new OffscreenCanvas(0, 0);
  const strip = canvas.getContext("2d", { willReadFrequently: true })!;

  const readFrameNumber = (width: number, height: number) => {
    const barTop = barTopRow(width, height);
    if (barTop === undefined) return undefined;
    const barHeight = height - barTop;
    if (canvas.width !== width || canvas.height !== barHeight) {
      canvas.width = width;
      canvas.height = barHeight;
    }
    strip.drawImage(video, 0, barTop, width, barHeight, 0, 0, width, barHeight);
    const { data } = strip.getImageData(0, 0, width, barHeight);
    return decodeRgbaBar(new Uint8Array(data.buffer), width, height);
  };

  const readFrame: VideoFrameRequestCallback = (_now, frame) => {
    const frameNumber = readFrameNumber(frame.width, frame.height);
    if (frameNumber !== undefined) {
      const atMs = Math.round(frame.expectedDisplayTime - performance.now() + Date.now());
      void onMarkerPlayed("video", frameNumber, frame.mediaTime * 1000, atMs);
    }
    video.requestVideoFrameCallback(readFrame);
  };
  video.requestVideoFrameCallback(readFrame);
}

async function watchAudio(video: HTMLVideoElement, onMarkerPlayed: OnMarkerPlayed) {
  const ctx = new AudioContext();
  // Playwright routes do not see the requests of a worklet, so the page fetches the module itself.
  const tapModule = await fetch(new URL("./tap.js", import.meta.url));
  await ctx.audioWorklet.addModule(URL.createObjectURL(await tapModule.blob()));
  const tap = new AudioWorkletNode(ctx, "stream-doctor-tap");
  ctx.createMediaElementSource(video).connect(tap).connect(ctx.destination);

  const toMs = (samples: number) => (samples / ctx.sampleRate) * 1000;
  const reader = new ToneReader(ctx.sampleRate);
  let audioEnd = 0;
  const clockOffsetsMs: number[] = [];

  tap.port.onmessage = ({ data: [start, samples] }: MessageEvent<[number, Float32Array]>) => {
    // A block handled late reads the media clock too far ahead, so the lowest recent reading wins
    // until a seek moves the clock for good.
    const clockOffsetMs = video.currentTime * 1000 - toMs(start + samples.length);
    if (start !== audioEnd || clockOffsetMs > Math.min(...clockOffsetsMs) + 50) {
      clockOffsetsMs.length = 0;
      reader.reset();
    }
    audioEnd = start + samples.length;
    clockOffsetsMs.push(clockOffsetMs);
    if (clockOffsetsMs.length > 256) clockOffsetsMs.shift();

    const symbols = reader.push(samples);
    for (let i = 0; i < symbols.length; i += 2) {
      const mediaTimeMs = toMs(audioEnd - symbols[i + 1]) + Math.min(...clockOffsetsMs);
      void onMarkerPlayed("audio", symbols[i], mediaTimeMs);
    }
  };
}

/**
 * Calls `onMarkerPlayed` for every marked frame `video` shows and every audio symbol it plays. Audio
 * needs a secure context and an unmuted `video` that may play without a user gesture.
 */
export async function watch(video: HTMLVideoElement, onMarkerPlayed: OnMarkerPlayed) {
  await init();
  watchVideo(video, onMarkerPlayed);
  if (isSecureContext) await watchAudio(video, onMarkerPlayed);
}

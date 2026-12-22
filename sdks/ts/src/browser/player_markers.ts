import init, {
  barTopRow,
  decodeRgbaBar,
  toneDecode,
  toneFindAlignment,
  toneOffset,
  toneScanSymbols,
  toneSymbolBytes,
} from "../../wasm/stream_doctor_native_wasm.js";

type OnMarkerPlayed = (
  track: "video" | "audio",
  number: number,
  mediaTimeMs: number,
  atMs?: number
) => Promise<void>;

const MAX_FAILED_SYMBOLS = 8;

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
  const asBytes = (samples: Int16Array) =>
    new Uint8Array(samples.buffer, samples.byteOffset, samples.byteLength);
  const symbolLength = toneSymbolBytes(ctx.sampleRate) / 2;
  const scanLength = (toneScanSymbols() + 1) * symbolLength;
  let pcm = new Int16Array(0);
  let pcmEnd = 0;
  const clockOffsetsMs: number[] = [];
  let aligned = false;
  let failedSymbols = 0;

  tap.port.onmessage = ({ data: [start, samples] }: MessageEvent<[number, Float32Array]>) => {
    // A block handled late reads the media clock too far ahead, so the lowest recent reading wins
    // until a seek moves the clock for good.
    const clockOffsetMs = video.currentTime * 1000 - toMs(start + samples.length);
    if (start !== pcmEnd || clockOffsetMs > Math.min(...clockOffsetsMs) + 50) {
      clockOffsetsMs.length = 0;
      pcm = new Int16Array(0);
      aligned = false;
    }
    pcmEnd = start + samples.length;
    clockOffsetsMs.push(clockOffsetMs);
    if (clockOffsetsMs.length > 256) clockOffsetsMs.shift();

    const joined = new Int16Array(pcm.length + samples.length);
    joined.set(pcm);
    // Half scale keeps samples that overshoot full scale from wrapping around.
    joined.set(
      samples.map((sample) => sample * 16384),
      pcm.length
    );
    pcm = joined;

    while (pcm.length >= (aligned ? symbolLength : scanLength)) {
      if (!aligned) {
        const alignment = toneFindAlignment(asBytes(pcm), ctx.sampleRate);
        aligned = alignment !== undefined;
        failedSymbols = 0;
        pcm = pcm.subarray(alignment === undefined ? symbolLength : alignment / 2);
        continue;
      }
      const symbol = asBytes(pcm.subarray(0, symbolLength));
      const symbolNumber = toneDecode(symbol, ctx.sampleRate);
      if (symbolNumber !== undefined) {
        const offset = toneOffset(symbol, ctx.sampleRate, symbolNumber);
        if (offset !== undefined) {
          const symbolStart = pcmEnd - pcm.length + offset;
          const mediaTimeMs = toMs(symbolStart) + Math.min(...clockOffsetsMs);
          void onMarkerPlayed("audio", symbolNumber, mediaTimeMs);
        }
      }
      failedSymbols = symbolNumber === undefined ? failedSymbols + 1 : 0;
      aligned = failedSymbols < MAX_FAILED_SYMBOLS;
      pcm = pcm.subarray(symbolLength);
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

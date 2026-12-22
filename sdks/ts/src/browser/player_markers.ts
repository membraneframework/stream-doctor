import init, {
  barTopRow,
  decodeRgbaBar,
  toneDecode,
  toneFindAlignment,
  toneOffset,
  toneScanSymbols,
  toneSymbolBytes,
} from "../../wasm/stream_doctor_native_wasm.js";

let wasmReady: Promise<unknown> | undefined;

const MAX_ERROR_STREAK = 8;

const TAP = `registerProcessor("stream-doctor-tap", class extends AudioWorkletProcessor {
  process([input], [output]) {
    input.forEach((channel, i) => output[i].set(channel));
    if (input[0]) this.port.postMessage([currentFrame, input[0]]);
    return true;
  }
});`;

async function watchAudio(
  ctx: AudioContext,
  video: HTMLVideoElement,
  onSymbolPlayed: (symbolNumber: number, mediaTimeMs: number) => void
) {
  await ctx.audioWorklet.addModule("data:text/javascript," + encodeURIComponent(TAP));
  if (ctx.state === "closed") return;
  if (ctx.state === "suspended") {
    console.warn("stream-doctor: no audio markers until the page may play audio");
  }
  const tap = new AudioWorkletNode(ctx, "stream-doctor-tap");
  ctx.createMediaElementSource(video).connect(tap).connect(ctx.destination);

  const toMs = (frames: number) => (frames / ctx.sampleRate) * 1000;
  const bytes = (samples: Int16Array) =>
    new Uint8Array(samples.buffer, samples.byteOffset, samples.byteLength);
  const symbolLength = toneSymbolBytes(ctx.sampleRate) / 2;
  const scanLength = (toneScanSymbols() + 1) * symbolLength;
  let pcm = new Int16Array(0);
  let endFrame = 0;
  const mediaOffsetsMs: number[] = [];
  let synced = false;
  let errorStreak = 0;

  tap.port.onmessage = ({ data: [frame, samples] }: MessageEvent<[number, Float32Array]>) => {
    // A block handled late reads the media clock too far ahead, so the lowest recent reading wins
    // until a seek moves the clock for good.
    const mediaOffsetMs = video.currentTime * 1000 - toMs(frame + samples.length);
    if (frame !== endFrame || mediaOffsetMs > Math.min(...mediaOffsetsMs) + 50) {
      mediaOffsetsMs.length = 0;
      pcm = new Int16Array(0);
      synced = false;
    }
    endFrame = frame + samples.length;
    mediaOffsetsMs.push(mediaOffsetMs);
    if (mediaOffsetsMs.length > 256) mediaOffsetsMs.shift();

    const joined = new Int16Array(pcm.length + samples.length);
    joined.set(pcm);
    // Half scale keeps samples that overshoot full scale from wrapping around.
    joined.set(
      samples.map((sample) => sample * 16384),
      pcm.length
    );
    pcm = joined;

    while (pcm.length >= (synced ? symbolLength : scanLength)) {
      let used = symbolLength;
      try {
        if (synced) {
          const window = bytes(pcm.subarray(0, symbolLength));
          const symbolNumber = toneDecode(window, ctx.sampleRate);
          errorStreak = 0;
          const offset = toneOffset(window, ctx.sampleRate, symbolNumber);
          if (offset !== undefined) {
            const startFrame = endFrame - pcm.length + offset;
            onSymbolPlayed(symbolNumber, toMs(startFrame) + Math.min(...mediaOffsetsMs));
          }
        } else {
          used = toneFindAlignment(bytes(pcm), ctx.sampleRate) / 2;
          synced = true;
        }
      } catch (e) {
        if (e instanceof WebAssembly.RuntimeError) {
          tap.port.onmessage = null;
          throw e;
        }
        if (synced && ++errorStreak >= MAX_ERROR_STREAK) {
          synced = false;
          errorStreak = 0;
        }
      }
      pcm = pcm.subarray(used);
    }
  };
}

function watchVideo(
  video: HTMLVideoElement,
  onFrameShown: (frameNumber: number, mediaTimeMs: number, atMs: number) => void
): () => void {
  let bar: OffscreenCanvasRenderingContext2D | undefined;
  let warnedSize: string | null = null;

  const decodeFrame = ({ width, height }: VideoFrameCallbackMetadata): number | null => {
    let barTop: number;
    try {
      barTop = barTopRow(width, height);
    } catch (e) {
      if (e instanceof WebAssembly.RuntimeError) throw e;
      const size = `${width}x${height}`;
      if (warnedSize !== size) {
        warnedSize = size;
        console.warn(`stream-doctor: skipping ${size} frames, the marker bar does not fit:`, e);
      }
      return null;
    }
    const barHeight = height - barTop;
    if (bar?.canvas.width !== width || bar.canvas.height !== barHeight) {
      const canvas = new OffscreenCanvas(width, barHeight);
      bar = canvas.getContext("2d", { willReadFrequently: true })!;
    }
    bar.drawImage(video, 0, barTop, width, barHeight, 0, 0, width, barHeight);
    const { data } = bar.getImageData(0, 0, width, barHeight);
    try {
      return decodeRgbaBar(new Uint8Array(data.buffer), width, height);
    } catch (e) {
      // No marker or a damaged one, which is normal for black or corrupted frames.
      if (e instanceof WebAssembly.RuntimeError) throw e;
      return null;
    }
  };

  const onFrame: VideoFrameRequestCallback = (_now, metadata) => {
    let frameNumber: number | null;
    try {
      frameNumber = decodeFrame(metadata);
    } catch (e) {
      // A wasm panic or an unreadable canvas fails the same way on every frame.
      console.error("stream-doctor: stopped watching the video:", e);
      return;
    }
    if (frameNumber !== null) {
      const atMs = Math.round(metadata.expectedDisplayTime - performance.now() + Date.now());
      onFrameShown(frameNumber, metadata.mediaTime * 1000, atMs);
    }
    handle = video.requestVideoFrameCallback(onFrame);
  };

  let handle = video.requestVideoFrameCallback(onFrame);
  return () => video.cancelVideoFrameCallback(handle);
}

/**
 * Calls `onMarkerPlayed` for every marked frame `video` shows, with its media time and its display
 * time (Unix epoch milliseconds), until the returned function is called. Also for every audio symbol
 * it plays, which needs a secure context and an unmuted `video` that may play without a user
 * gesture.
 */
export function watch(
  video: HTMLVideoElement,
  onMarkerPlayed: (
    track: "video" | "audio",
    number: number,
    mediaTimeMs: number,
    atMs?: number
  ) => void | Promise<void>
): () => void {
  wasmReady ??= init();
  let stopped = false;
  let stopVideo: (() => void) | undefined;
  const ctx = new AudioContext();

  const report = (callback: () => void | Promise<void>) => {
    Promise.resolve()
      .then(callback)
      .catch((e) => console.warn("stream-doctor: reporting failed:", e));
  };

  wasmReady.then(
    () => {
      if (stopped) return;
      stopVideo = watchVideo(video, (frameNumber, mediaTimeMs, atMs) =>
        report(() => onMarkerPlayed("video", frameNumber, mediaTimeMs, atMs))
      );
      watchAudio(ctx, video, (symbolNumber, mediaTimeMs) =>
        report(() => onMarkerPlayed("audio", symbolNumber, mediaTimeMs))
      ).catch((e) => console.error("stream-doctor: cannot listen to the audio:", e));
    },
    (e) => console.error("stream-doctor: cannot load the wasm decoder:", e)
  );

  return () => {
    stopped = true;
    stopVideo?.();
    void ctx.close();
  };
}

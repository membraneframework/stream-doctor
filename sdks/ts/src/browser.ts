import init, { barTopRow, decodeRgbaBar } from "../wasm/stream_doctor_native_wasm.js";

export type * from "./types.ts";

let wasmReady: Promise<unknown> | undefined;

type MeasurementCanvas = {
  canvas: OffscreenCanvas;
  ctx: OffscreenCanvasRenderingContext2D;
};

function canvasFor(
  canvas: MeasurementCanvas | null,
  metadata: VideoFrameCallbackMetadata,
  barHeight: number
): MeasurementCanvas {
  if (canvas && canvas.canvas.width === metadata.width && canvas.canvas.height === barHeight) {
    return canvas;
  }
  const newCanvas = new OffscreenCanvas(metadata.width, barHeight);
  const ctx = newCanvas.getContext("2d", { willReadFrequently: true })!;
  return { canvas: newCanvas, ctx };
}

/**
 * Calls `onFrameDecoded` with the frame number and the display time (Unix epoch milliseconds) of
 * every marked frame `video` shows, until the returned function is called. Pass the arguments on to
 * `Viewer.browserFrame` of the Node SDK, e.g. through Playwright's `page.exposeFunction`.
 */
export function watch(
  video: HTMLVideoElement,
  onFrameDecoded: (frameNumber: number, atMs: number) => void | Promise<void>
): () => void {
  wasmReady ??= init();
  let stopped = false;
  let stopHandle: number | undefined;
  let canvas: MeasurementCanvas | null = null;
  let warnedSize: string | null = null;

  const decodeFrame = (metadata: VideoFrameCallbackMetadata): number | null => {
    let barTop: number;
    try {
      barTop = barTopRow(metadata.width, metadata.height);
    } catch (e) {
      if (e instanceof WebAssembly.RuntimeError) throw e;
      const size = `${metadata.width}x${metadata.height}`;
      if (warnedSize !== size) {
        warnedSize = size;
        console.warn(`stream-doctor: skipping ${size} frames, the marker bar does not fit:`, e);
      }
      return null;
    }
    const barHeight = metadata.height - barTop;
    canvas = canvasFor(canvas, metadata, barHeight);
    canvas.ctx.drawImage(
      video,
      0,
      barTop,
      metadata.width,
      barHeight,
      0,
      0,
      metadata.width,
      barHeight
    );
    const { data } = canvas.ctx.getImageData(0, 0, metadata.width, barHeight);
    try {
      return decodeRgbaBar(new Uint8Array(data.buffer), metadata.width, metadata.height);
    } catch (e) {
      // No marker or a damaged one, which is normal for black or corrupted frames.
      if (e instanceof WebAssembly.RuntimeError) throw e;
      return null;
    }
  };

  const report = (frameNumber: number, atMs: number) => {
    Promise.resolve()
      .then(() => onFrameDecoded(frameNumber, atMs))
      .catch((e) => console.warn("stream-doctor: onFrameDecoded failed:", e));
  };

  const onFrame: VideoFrameRequestCallback = (_now, metadata) => {
    if (stopped) return;
    let frameNumber: number | null;
    try {
      frameNumber = decodeFrame(metadata);
    } catch (e) {
      // A wasm panic or an unreadable canvas fails the same way on every frame.
      stopped = true;
      console.error("stream-doctor: stopped watching the video:", e);
      return;
    }
    if (frameNumber !== null) {
      report(
        frameNumber,
        Math.round(metadata.expectedDisplayTime - performance.now() + Date.now())
      );
    }
    stopHandle = video.requestVideoFrameCallback(onFrame);
  };

  wasmReady.then(
    () => {
      if (!stopped) stopHandle = video.requestVideoFrameCallback(onFrame);
    },
    (e) => console.error("stream-doctor: cannot load the wasm decoder:", e)
  );

  return () => {
    stopped = true;
    if (stopHandle !== undefined) video.cancelVideoFrameCallback(stopHandle);
  };
}

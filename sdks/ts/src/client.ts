import type { Metrics, Status, ViewerStatus, StreamerStatus } from "./types.ts";

export const TERMINAL_STATUSES: Status[] = ["ended", "failed", "stopped"];

/** A viewer of a session. */
export class Viewer {
  daemonUrl: string;
  id: string;

  constructor(daemonUrl: string, id: string) {
    this.daemonUrl = daemonUrl;
    this.id = id;
  }

  /** Current state of the viewer. */
  status(): Promise<ViewerStatus> {
    return api("GET", `/viewers/${this.id}`, null, this.daemonUrl);
  }

  /** Metrics collected so far. */
  async metrics(): Promise<Metrics> {
    const { metrics } = await this.status();
    return metrics;
  }

  /** Resolves once the viewer ends, fails or is stopped, calling `onUpdate` with each polled state. */
  async waitUntilDone({
    intervalMs = 1000,
    onUpdate,
  }: {
    intervalMs?: number;
    onUpdate?: (viewer: ViewerStatus) => void;
  } = {}): Promise<ViewerStatus> {
    for (;;) {
      const viewer = await this.status();
      onUpdate?.(viewer);
      if (TERMINAL_STATUSES.includes(viewer.status)) return viewer;
      await sleep(intervalMs);
    }
  }

  /** Stops the viewer and returns its final metrics. */
  async stop(): Promise<Metrics> {
    const { metrics } = await api<ViewerStatus>(
      "DELETE",
      `/viewers/${this.id}`,
      null,
      this.daemonUrl
    );
    return metrics;
  }

  /** Reports that a browser showed frame `frameNumber` at `atMs` (Unix epoch milliseconds), for the `browser_latency` metric. */
  async browserFrame(frameNumber: number, atMs: number): Promise<void> {
    await api(
      "POST",
      `/viewers/${this.id}/browser_frame`,
      { frame_number: frameNumber, at_ms: atMs },
      this.daemonUrl
    );
  }

  /** Reports that a browser played video frame or audio symbol `number` at `mediaTimeMs` of its media timeline, for the `browser_desync` metric. */
  async browserMarker(
    track: "video" | "audio",
    number: number,
    mediaTimeMs: number
  ): Promise<void> {
    await api(
      "POST",
      `/viewers/${this.id}/browser_marker`,
      { track, number, media_time_ms: mediaTimeMs },
      this.daemonUrl
    );
  }
}

/** The streamer of a session. */
export class Streamer {
  daemonUrl: string;
  ready: Promise<StreamerStatus>;

  constructor(daemonUrl: string, ready: Promise<StreamerStatus>) {
    this.daemonUrl = daemonUrl;
    this.ready = ready;
    ready.catch(() => {});
  }

  /** Current state of the streamer. */
  status(): Promise<StreamerStatus> {
    return this.ready.then(() => api("GET", "/streamer", null, this.daemonUrl));
  }

  /** Resolves once the stream is live, rejects if it ends or fails first. */
  async waitUntilLive({
    timeoutMs = 60_000,
    intervalMs = 250,
  }: { timeoutMs?: number; intervalMs?: number } = {}): Promise<StreamerStatus> {
    await this.ready;
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      const streamer = await api<StreamerStatus>("GET", "/streamer", null, this.daemonUrl);
      if (streamer.live) return streamer;
      if (TERMINAL_STATUSES.includes(streamer.status)) {
        throw new Error(
          `streamer ${streamer.status} before going live${streamer.error ? `: ${streamer.error}` : ""}`
        );
      }
      if (Date.now() > deadline) throw new Error(`streamer not live within ${timeoutMs} ms`);
      await sleep(intervalMs);
    }
  }

  /** Stops publishing. */
  async stop(): Promise<StreamerStatus> {
    await this.ready;
    return api("DELETE", "/streamer", null, this.daemonUrl);
  }
}

export async function api<T>(
  method: string,
  path: string,
  body: object | null,
  daemonUrl: string
): Promise<T> {
  let res: Response;
  try {
    res = await fetch(daemonUrl + path, {
      method,
      headers: body ? { "content-type": "application/json" } : undefined,
      body: body ? JSON.stringify(body) : undefined,
    });
  } catch (e) {
    throw new Error(
      `${method} ${path}: cannot reach ${daemonUrl} (is the daemon running?): ${(e as Error).message}`
    );
  }
  const text = await res.text();
  if (!res.ok) throw new Error(`${method} ${path}: HTTP ${res.status}: ${text}`);
  return JSON.parse(text);
}

export const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

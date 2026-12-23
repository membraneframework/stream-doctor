import { spawn, type ChildProcess } from "node:child_process";
import fs from "node:fs";
import { createRequire } from "node:module";
import net, { type AddressInfo } from "node:net";
import os from "node:os";
import path from "node:path";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";
import { fileURLToPath } from "node:url";

const LOG_FILE = path.join(os.tmpdir(), "stream_doctor.log");

const PLATFORM_PACKAGES: Record<string, string> = {
  "darwin-arm64": "@stream-doctor/darwin-arm64",
  "linux-arm64": "@stream-doctor/linux-arm64",
  "linux-x64": "@stream-doctor/linux-x64",
};

const TERMINAL_STATUSES: Status[] = ["ended", "failed", "stopped"];

/**
 * Lifecycle state of a streamer or viewer.
 * @category Status
 */
export type Status =
  "streaming" | "receiving" | "waiting_for_playlist" | "ended" | "failed" | "stopped";

/**
 * H.264 profile of the video in a synthetic input.
 * @category Streamer input
 */
export type VideoProfile = "baseline" | "main" | "high";

/**
 * x264 preset of the video in a synthetic input, trading encoding speed for compression as the [FFmpeg H.264 encoding guide](https://trac.ffmpeg.org/wiki/Encode/H.264) describes.
 * @category Streamer input
 */
export type Preset =
  | "ultrafast"
  | "superfast"
  | "veryfast"
  | "faster"
  | "fast"
  | "medium"
  | "slow"
  | "slower"
  | "veryslow"
  | "placebo";

/**
 * x264 tune of the video in a synthetic input, described in the [FFmpeg H.264 encoding guide](https://trac.ffmpeg.org/wiki/Encode/H.264).
 * @category Streamer input
 */
export type Tune = "film" | "animation" | "grain" | "stillimage" | "fastdecode" | "zerolatency";

/**
 * AAC profile of the audio in a synthetic input.
 * @category Streamer input
 */
export type AudioProfile = "mpeg4_lc" | "mpeg2_lc";

/**
 * Sample rates the AAC encoder accepts.
 * @category Streamer input
 */
export type SampleRate = 12000 | 16000 | 24000 | 32000 | 44100 | 48000 | 64000 | 88200;

/**
 * Settings for a synthetic input. Anything left out keeps the daemon default.
 * @category Streamer input
 */
export interface SyntheticInput {
  video?: {
    width?: number;
    height?: number;
    /** A whole number of frames per second, or [numerator, denominator] for rates like 30000/1001. */
    fps?: number | [number, number];
    gop_size?: number;
    preset?: Preset;
    tune?: Tune;
    profile?: VideoProfile;
    crf?: number;
    bitrate?: number;
  };
  audio?: { sample_rate?: SampleRate; bitrate?: number; profile?: AudioProfile };
  /** Seconds to stream. When omitted, the stream never ends. */
  duration?: number;
}

/**
 * A synthetic input as the daemon resolved it, with every default filled in.
 * @category Streamer input
 */
export interface ResolvedSyntheticInput {
  video: {
    width: number;
    height: number;
    fps: [number, number];
    gop_size: number;
    preset: Preset;
    tune: Tune;
    profile: VideoProfile | null;
    crf: number | null;
    bitrate: number | null;
  };
  audio: { sample_rate: SampleRate; bitrate: number | null; profile: AudioProfile };
  duration: number | null;
}

/**
 * What a streamer should send: an MP4 file the daemon reads, or an input it generates. A file is not sent as it is: the daemon draws the marker bar on its video, replaces its audio with the marker tones, and encodes both again as H.264 and mono 48 kHz AAC with fixed settings.
 * @category Streamer input
 */
export type StreamerInput =
  { file: string; synthetic?: never } | { file?: never; synthetic: SyntheticInput };

/**
 * Whether a metric has a value yet.
 * @category Metrics
 */
export type MetricStatus = "waiting" | "measured";

/**
 * A metric that needs this session's streamer is `not_measured` for a viewer added with `externalStreamer`.
 * @category Metrics
 */
export type StreamerDependentMetricStatus = MetricStatus | "not_measured";

/**
 * Over all samples, in milliseconds.
 * @category Metrics
 */
export interface Distribution {
  min: number;
  median: number;
  max: number;
  avg: number;
  std_dev: number;
  recent: number[];
}

/**
 * Whether the ingest accepted the RTMP publish, and how long after the streamer started.
 * @category Metrics
 */
export interface RtmpPublish {
  status: MetricStatus;
  connection_status: "connecting" | "connected" | "failed" | "dropped";
  connect_ms: number | null;
}

/**
 * State of the streamer, as reported by the daemon.
 * @category Status
 */
export interface StreamerStatus {
  input: { file: string } | { synthetic: ResolvedSyntheticInput };
  rtmp_url: string;
  status: Status;
  error: string | null;
  live: boolean;
  metrics: { rtmp_publish?: RtmpPublish; error?: string };
}

/**
 * Time from the streamer sending a frame to the player showing it.
 * @category Metrics
 */
export interface PlayerLatency {
  status: StreamerDependentMetricStatus;
  latency_ms: Distribution | null;
}

/**
 * How far audio runs ahead of video, as a viewer measures it. Negative when audio lags.
 * @category Metrics
 */
export interface Desync {
  status: MetricStatus;
  video_frame_duration_ms: number | null;
  audio_ahead_ms: Distribution | null;
}

/**
 * Time from the streamer starting to the first segment appearing. Needs `addViewer()` before `startStreamer()`.
 * @category Metrics
 */
export interface TimeToFirstFrame {
  status: StreamerDependentMetricStatus | "missed_first_frame" | "no_streamer";
  value_ms: number | null;
}

/**
 * `count` numbers missing from `frame` on, or `count` extra arrivals of `frame`.
 * @category Metrics
 */
export interface FrameRun {
  frame: number;
  count: number;
}

/**
 * Numbers in the order they arrived, and how far the deepest of them fell back.
 * @category Metrics
 */
export interface FrameReordering {
  frames: number[];
  depth: number;
}

/**
 * Every field is `null` until the track is decoded.
 * @category Metrics
 */
export interface FrameFaults {
  reordered: {
    /** Frames numbered lower than the frame that arrived just before them. */
    total_count: number | null;
    max_depth: number | null;
    events: FrameReordering[] | null;
  };
  missing: {
    total_count: number | null;
    max_in_a_row: number | null;
    events: FrameRun[] | null;
  };
  duplicated: {
    total_count: number | null;
    max_repeated: number | null;
    events: FrameRun[] | null;
  };
}

/**
 * Frames that arrived out of order, went missing or arrived more than once, told apart by their markers.
 * @category Metrics
 */
export interface FrameSequence {
  status: MetricStatus;
  method: "markers";
  video: FrameFaults;
  audio: FrameFaults;
}

/**
 * How long a frame takes to become downloadable.
 * @category Metrics
 */
export interface AvailabilityLatency {
  status: StreamerDependentMetricStatus;
  latency_ms: Distribution | null;
}

/**
 * How the media playlist reloads were answered, counted once the playlist lists a segment.
 * @category Metrics
 */
export interface PlaylistRequests {
  status: MetricStatus;
  requests: number;
  failed: number;
  timeouts: number;
  http_statuses: Record<string, number>;
  /** `null` until a reload is answered, even once `status` is `measured`. */
  response_ms: Distribution | null;
}

/**
 * How long the media playlist goes without a new segment. `stale` counts ages past 1.5 target durations.
 * @category Metrics
 */
export interface PlaylistAge {
  status: MetricStatus;
  target_duration_ms: number | null;
  current_age_ms: number | null;
  age_ms: Distribution | null;
  stale: number;
}

/**
 * How long faults of one kind lasted, in milliseconds.
 * @category Metrics
 */
export interface ContentFaults {
  /**
   * `min`, `max`, `median`, `avg`, `std_dev` and `total` of all faults.
   * `null` until the track is decoded.
   */
  duration_ms: {
    min: number | null;
    max: number | null;
    median: number | null;
    avg: number | null;
    std_dev: number | null;
    total: number;
  } | null;
  /** The newest ones, each with the pts it starts at. `null` until the track is decoded. */
  events: { start_ms: number; duration_ms: number }[] | null;
}

/**
 * A black picture, and audio below -60 dBFS for at least 200 ms.
 * @category Metrics
 */
export interface Content {
  status: MetricStatus;
  video: { black: ContentFaults };
  audio: { silence: ContentFaults };
}

/**
 * Metrics collected by a viewer.
 * @category Metrics
 */
export interface Metrics {
  player_latency?: PlayerLatency;
  player_desync?: Desync;
  stream_desync?: Desync;
  time_to_first_frame?: TimeToFirstFrame;
  frame_sequence?: FrameSequence;
  availability_latency?: AvailabilityLatency;
  playlist_requests?: PlaylistRequests;
  playlist_age?: PlaylistAge;
  content?: Content;
  error?: string;
}

/**
 * A track a variant declares in its CODECS attribute.
 * @category Status
 */
export type Track = VideoTrack | AudioTrack | UnknownTrack;

/**
 * An H.264 track.
 * @category Status
 */
export interface VideoTrack {
  type: "video";
  codec: "h264";
  profile: string | null;
  level: string | null;
}

/**
 * An AAC track.
 * @category Status
 */
export interface AudioTrack {
  type: "audio";
  codec: "aac";
  profile: string | null;
  level: null;
}

/**
 * A codec string this SDK does not parse, kept verbatim.
 * @category Status
 */
export interface UnknownTrack {
  type: "unknown";
  raw: string;
}

/**
 * Frame size a variant declares, in pixels.
 * @category Status
 */
export interface Resolution {
  width: number;
  height: number;
}

/**
 * One variant of an HLS stream, as its playlists declare it.
 * @category Status
 */
export interface Variant {
  id: number;
  uri: string;
  container: "mpeg_ts" | "cmaf" | null;
  /** "vod" once the playlist carries EXT-X-ENDLIST, whatever type it declared. */
  playlist_type: "live" | "event" | "vod" | "unknown";
  bandwidth: number | null;
  average_bandwidth: number | null;
  resolution: Resolution | null;
  frame_rate: number | null;
  name: string | null;
  codecs: string | null;
  /** Read from the media when the playlist declares no CODECS attribute, "unknown" when that fails too. */
  tracks: Track[] | "unknown";
}

/**
 * What a stream declares about itself in its playlists, read once the playlist appears.
 * @category Status
 */
export interface PlaylistDescription {
  variants: Variant[];
  error: string | null;
}

/**
 * State of a viewer, as reported by the daemon.
 * @category Status
 */
export interface ViewerStatus {
  id: string;
  hls_url: string;
  status: Status;
  error: string | null;
  /** Null until the playlist has been read. */
  playlist: PlaylistDescription | null;
  metrics: Metrics;
}

/**
 * State of the whole daemon.
 * @category Status
 */
export interface DaemonStatus {
  streamer: StreamerStatus | null;
  viewers: ViewerStatus[];
}

/**
 * Spawns a daemon from `binary` (the bundled one by default) on `port` (a free one by default), or connects to a running one when `daemonUrl` is set.
 * @param options
 * @param options.daemonUrl - URL of a daemon that is already running, which cannot be combined with `binary` or `port`.
 * @param options.binary - Path to the daemon binary to spawn instead of the bundled one.
 * @param options.port - Port the spawned daemon listens on.
 * @example
 * ```ts
 * const session = await stream_doc.session();
 * const viewer = await session.addViewer(hlsUrl);
 * const streamer = session.startStreamer(rtmpUrl, { synthetic: {} });
 * await streamer.waitUntilLive();
 * // ... let it measure ...
 * const metrics = await viewer.stop();
 * await session.close();
 * ```
 * @category Session
 */
export async function session({
  daemonUrl,
  binary,
  port,
}: { daemonUrl?: string; binary?: string; port?: number } = {}): Promise<Session> {
  if (daemonUrl) {
    if (binary !== undefined || port !== undefined) {
      throw new Error(
        "`daemonUrl` connects to a running daemon, it cannot be combined with `binary` or `port`"
      );
    }
    await api("GET", "/status", null, daemonUrl);
    return new Session(daemonUrl, null);
  }
  let installDir: string | undefined;
  if (!binary) {
    binary = bundledBinary() ?? undefined;
    if (!binary) {
      throw new Error(
        `no stream_doctor binary bundled for ${process.platform}-${process.arch}, pass one with \`binary\` or a running daemon with \`daemonUrl\``
      );
    }
    installDir = path.join(path.dirname(binary), "..", ".burrito");
  }
  port ??= await freePort();
  const url = `http://localhost:${port}`;
  const child = await spawnDaemon(binary, url, port, installDir);
  return new Session(url, child, LOG_FILE);
}

/**
 * Writes the marked synthetic stream, or a marked copy of your own MP4, to `path`, and resolves once it is written. Use the file when the stream has to reach your infrastructure some other way than RTMP, for example published over SRT with FFmpeg. Add the viewer with `externalStreamer` then, and expect no `time_to_first_frame`, `availability_latency` or `player_latency`, because the daemon does not know when each frame was sent.
 * @param path - Where the MP4 is written.
 * @param input - A synthetic input with a `duration`, or the MP4 file to mark.
 * @param options - The same options as {@link session} takes.
 * @category Utilities
 */
export async function writeMarkedFile(
  path: string,
  input: { synthetic: SyntheticInput & { duration: number } } | { file: string },
  options: { daemonUrl?: string; binary?: string; port?: number } = {}
): Promise<void> {
  const s = await session(options);
  try {
    const res = await fetch(s.daemonUrl + "/files", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ input }),
    });
    if (!res.ok || !res.body)
      throw new Error(`POST /files: HTTP ${res.status}: ${await res.text()}`);
    await pipeline(Readable.fromWeb(res.body), fs.createWriteStream(path));
  } finally {
    await s.close();
  }
}

/**
 * Path to the daemon binary bundled for this platform, or null if there is none.
 * @category Utilities
 */
export function bundledBinary(): string | null {
  const pkg = PLATFORM_PACKAGES[`${process.platform}-${process.arch}`];
  if (!pkg) return null;
  try {
    return createRequire(import.meta.url).resolve(`${pkg}/bin/stream_doctor`);
  } catch {
    return null;
  }
}

/**
 * A connection to the daemon, grouping one streamer and any number of viewers.
 * @category Session
 */
class Session {
  /** URL of the daemon this session talks to. */
  daemonUrl: string;
  /** @internal */
  child: ChildProcess | null;
  /** File the spawned daemon logs to, or null when the session connected to a running one. */
  logFile: string | null;

  constructor(daemonUrl: string, child: ChildProcess | null, logFile: string | null = null) {
    this.daemonUrl = daemonUrl;
    this.child = child;
    this.logFile = logFile;
  }

  /**
   * Starts publishing `input`, a file or a synthetic source generated by the daemon, to `rtmpUrl`.
   * @param rtmpUrl - RTMP URL of your ingest.
   * @param input - `{ file }` with a path the daemon can read, or `{ synthetic }` with the settings to generate from.
   */
  startStreamer(rtmpUrl: string, input: StreamerInput): Streamer {
    const ready = api<StreamerStatus>(
      "POST",
      "/streamer",
      { input, rtmp_url: rtmpUrl },
      this.daemonUrl
    );
    return new Streamer(this.daemonUrl, ready);
  }

  /**
   * Starts a viewer collecting metrics from the HLS playlist at `hlsUrl`.
   * @param hlsUrl - URL of the multivariant or media playlist. It does not have to be reachable yet: the daemon keeps requesting it for 2 minutes, and the viewer fails if no segment is listed by then.
   * @param options
   * @param options.externalStreamer - Set when the stream is not published by this session, so `time_to_first_frame`, `availability_latency` and `player_latency` are not measured.
   */
  async addViewer(
    hlsUrl: string,
    { externalStreamer = false }: { externalStreamer?: boolean } = {}
  ): Promise<Viewer> {
    const { id } = await api<ViewerStatus>(
      "POST",
      "/viewers",
      { hls_url: hlsUrl, external_streamer: externalStreamer },
      this.daemonUrl
    );
    return new Viewer(this.daemonUrl, id);
  }

  /** Current state of the daemon. */
  status(): Promise<DaemonStatus> {
    return api("GET", "/status", null, this.daemonUrl);
  }

  /** Stops the daemon if this session spawned it. */
  close(): Promise<void> {
    const child = this.child;
    if (!child || child.exitCode !== null || child.pid === undefined) return Promise.resolve();
    const pid = child.pid;
    return new Promise((resolve) => {
      setTimeout(() => process.kill(-pid, "SIGKILL"), 5000).unref();
      child.once("exit", () => resolve());
      process.kill(-pid, "SIGTERM");
    });
  }
}

/**
 * The streamer of a session.
 * @category Session
 */
class Streamer {
  /** @internal */
  daemonUrl: string;
  /** @internal */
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

  /**
   * Resolves once the stream is live, rejects if it ends or fails first.
   * @param options
   * @param options.timeoutMs - How long to wait before rejecting, 60 seconds by default.
   * @param options.intervalMs - How often the daemon is polled, 250 ms by default.
   */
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

/**
 * The parts of a Playwright `Locator` that `Viewer.attachPlayer` uses.
 * @category Session
 */
export interface VideoLocator {
  page(): {
    exposeFunction(name: string, callback: (...args: any[]) => unknown): Promise<unknown>;
    route(url: string, handler: (route: any) => unknown): Promise<unknown>;
  };
  evaluate(pageFunction: (video: any) => unknown): Promise<unknown>;
}

/**
 * A viewer of a session.
 * @category Session
 */
class Viewer {
  /** @internal */
  daemonUrl: string;
  /** Id the daemon gave this viewer. */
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

  /** Attaches a real player, the `video` element of a Playwright page, so the viewer also reports the `player_latency` and `player_desync` metrics measured in it (`player_desync` only when the video is unmuted). */
  async attachPlayer(video: VideoLocator): Promise<void> {
    const page = video.page();
    await page.exposeFunction("streamDoctorMarker", this.playerMarker.bind(this));
    await page.route("**/__stream_doctor__/**", (route) => {
      const file = new URL(route.request().url()).pathname.split("/__stream_doctor__/")[1];
      return route.fulfill({ path: fileURLToPath(new URL(`../../${file}`, import.meta.url)) });
    });
    await video.evaluate(async (element) => {
      const { watch } = await import("/__stream_doctor__/dist/browser/player_markers.js" as string);
      await watch(element, (globalThis as any).streamDoctorMarker);
    });
  }

  /**
   * Resolves once the viewer ends, fails or is stopped, calling `onUpdate` with each polled state.
   * @param options
   * @param options.intervalMs - How often the daemon is polled, 1000 ms by default.
   * @param options.onUpdate - Called with the viewer's state after every poll.
   */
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

  /** Reports that a player played video frame or audio symbol `number` at `mediaTimeMs` of its media timeline, and showed the frame at `atMs` (Unix epoch milliseconds), for the `player_desync` and `player_latency` metrics. */
  private async playerMarker(
    track: "video" | "audio",
    number: number,
    mediaTimeMs: number,
    atMs?: number
  ): Promise<void> {
    await api(
      "POST",
      `/viewers/${this.id}/player_marker`,
      { track, number, media_time_ms: mediaTimeMs, at_ms: atMs },
      this.daemonUrl
    );
  }
}

export type { Session, Streamer, Viewer };

async function spawnDaemon(
  binary: string,
  daemonUrl: string,
  port: number,
  installDir?: string
): Promise<ChildProcess> {
  if (!fs.existsSync(binary)) {
    throw new Error(`${binary} not found, build it with: MIX_ENV=prod mix release`);
  }
  const env = {
    ...process.env,
    STREAM_DOCTOR_EXIT_ON_STDIN_EOF: "1",
    PORT: String(port),
    ...(installDir ? { STREAM_DOCTOR_INSTALL_DIR: installDir } : {}),
  };
  const log = fs.openSync(LOG_FILE, "a");
  const child = spawn(binary, [], { stdio: ["pipe", log, log], detached: true, env });
  child.on("exit", () => fs.closeSync(log));
  for (const deadline = Date.now() + 120_000; Date.now() < deadline;) {
    if (child.exitCode !== null) {
      throw new Error(`daemon exited with ${child.exitCode}, see ${LOG_FILE}`);
    }
    await sleep(1000);
    try {
      await api("GET", "/status", null, daemonUrl);
      return child;
    } catch {}
  }
  throw new Error(`daemon didn't come up in 2 minutes, see ${LOG_FILE}`);
}

async function api<T>(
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

function freePort(): Promise<number> {
  return new Promise((resolve, reject) => {
    const probe = net.createServer();
    probe.once("error", reject);
    probe.listen(0, () => {
      const { port } = probe.address() as AddressInfo;
      probe.close(() => resolve(port));
    });
  });
}

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

// The daemon's JSON API, as types only: what its routes (daemon/lib/stream_doctor/api.ex)
// accept and return. Every other module imports these, and none of it exists at runtime.

/** Lifecycle state of a streamer or viewer. */
export type Status =
  "streaming" | "receiving" | "waiting_for_playlist" | "ended" | "failed" | "stopped";

/** H.264 profiles the generator encodes to; the generator emits 8-bit I420, so 10-bit and 4:2:2 are out. */
export type VideoProfile = "baseline" | "main" | "high";

/** x264 presets, from fastest to smallest. */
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

/** x264 tunings. */
export type Tune = "film" | "animation" | "grain" | "stillimage" | "fastdecode" | "zerolatency";

/** AAC profiles the generator encodes to. */
export type AudioProfile = "mpeg4_lc" | "mpeg2_lc";

/** Sample rates the AAC encoder accepts. */
export type SampleRate = 12000 | 16000 | 24000 | 32000 | 44100 | 48000 | 64000 | 88200;

/** Settings for a synthetic input; anything left out keeps the daemon default. */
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
  /** Seconds to stream; omitted means the stream never ends. */
  duration?: number;
}

/** A synthetic input as the daemon resolved it, with every default filled in. */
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

/** What a streamer should send: a file the daemon reads, or an input it generates. */
export type StreamerInput =
  { file: string; synthetic?: never } | { file?: never; synthetic: SyntheticInput };

export type MetricStatus = "waiting" | "measured";

export type StreamerDependentMetricStatus = MetricStatus | "not_measured";

/** Over all samples, in milliseconds. */
export interface Distribution {
  min: number;
  median: number;
  max: number;
  avg: number;
  std_dev: number;
  recent: number[];
}

/** Whether the ingest accepted the RTMP publish, and how long after the streamer started. */
export interface RtmpPublish {
  status: MetricStatus;
  connection_status: "connecting" | "connected" | "failed" | "dropped";
  connect_ms: number | null;
}

/** State of the streamer, as reported by the daemon. */
export interface StreamerStatus {
  input: { file: string } | { synthetic: ResolvedSyntheticInput };
  rtmp_url: string;
  status: Status;
  error: string | null;
  live: boolean;
  metrics: { rtmp_publish?: RtmpPublish; error?: string };
}

export interface BrowserLatency {
  status: MetricStatus;
  latency_ms: Distribution | null;
  recent_samples_ms: number[];
}

/** How far audio runs ahead of video, as a viewer measures it; negative when it lags. */
export interface Desync {
  status: MetricStatus;
  video_frame_duration_ms: number | null;
  audio_ahead_ms: Distribution | null;
}

/** Time from the streamer starting to the first segment appearing; needs `addViewer()` before `startStreamer()`. */
export interface TimeToFirstFrame {
  status: StreamerDependentMetricStatus | "missed_first_frame" | "no_streamer";
  value_ms: number | null;
}

/** `count` numbers missing from `frame` on, or `count` extra arrivals of `frame`. */
export interface FrameRun {
  frame: number;
  count: number;
}

/** Numbers in the order they arrived, and how far the deepest of them fell back. */
export interface FrameReordering {
  frames: number[];
  depth: number;
}

/** Every field is `null` until the track is decoded. */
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

export interface FrameSequence {
  status: MetricStatus;
  method: "markers";
  video: FrameFaults;
  audio: FrameFaults;
}

/** How long a frame takes to become downloadable. */
export interface AvailabilityLatency {
  status: StreamerDependentMetricStatus;
  latency_ms: Distribution | null;
}

/** How the media playlist reloads were answered, counted once the playlist lists a segment. */
export interface PlaylistRequests {
  status: MetricStatus;
  requests: number;
  failed: number;
  timeouts: number;
  http_statuses: Record<string, number>;
  /** `null` until a reload is answered, even once `status` is `measured`. */
  response_ms: Distribution | null;
}

/** How long the media playlist goes without a new segment; `stale` counts ages past 1.5 target durations. */
export interface PlaylistAge {
  status: MetricStatus;
  target_duration_ms: number | null;
  current_age_ms: number | null;
  age_ms: Distribution | null;
  stale: number;
}

/** How long faults of one kind lasted, in milliseconds. */
export interface ContentFaults {
  /**
   * `min`, `max`, `median`, `avg`, `std_dev` and `total` of all faults;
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
  /** The newest ones, each with the pts it starts at; `null` until the track is decoded. */
  events: { start_ms: number; duration_ms: number }[] | null;
}

/** A black picture, and audio below -60 dBFS for at least 200 ms. */
export interface Content {
  status: MetricStatus;
  video: { black: ContentFaults };
  audio: { silence: ContentFaults };
}

/** Metrics collected by a viewer. */
export interface Metrics {
  browser_latency?: BrowserLatency;
  browser_desync?: Desync;
  desync?: Desync;
  time_to_first_frame?: TimeToFirstFrame;
  frame_sequence?: FrameSequence;
  availability_latency?: AvailabilityLatency;
  playlist_requests?: PlaylistRequests;
  playlist_age?: PlaylistAge;
  content?: Content;
  error?: string;
}

/** A track a variant declares in its CODECS attribute. */
export type Track = VideoTrack | AudioTrack | UnknownTrack;

export interface VideoTrack {
  type: "video";
  codec: "h264";
  profile: string | null;
  level: string | null;
}

export interface AudioTrack {
  type: "audio";
  codec: "aac";
  profile: string | null;
  level: null;
}

/** A codec string this SDK does not parse, kept verbatim. */
export interface UnknownTrack {
  type: "unknown";
  raw: string;
}

/** Frame size a variant declares, in pixels. */
export interface Resolution {
  width: number;
  height: number;
}

/** One variant of an HLS stream, as declared by the packager. */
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

/** What a stream declares about itself in its playlists, read once the playlist appears. */
export interface PlaylistDescription {
  variants: Variant[];
  error: string | null;
}

/** State of a viewer, as reported by the daemon. */
export interface ViewerStatus {
  id: string;
  hls_url: string;
  status: Status;
  error: string | null;
  /** Null until the playlist has been read. */
  playlist: PlaylistDescription | null;
  metrics: Metrics;
}

/** State of the whole daemon. */
export interface DaemonStatus {
  streamer: StreamerStatus | null;
  viewers: ViewerStatus[];
}

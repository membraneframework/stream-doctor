# stream-doctor

**Playwright for your video pipeline.** stream-doctor publishes a stream into
your pipeline, watches what comes out the other end and turns the comparison
into metrics you can assert on. The goal is that regressions in sync, latency,
frame delivery or playback quality get caught by CI, not by someone clicking
through a list of manual checks before a release.

[![npm](https://img.shields.io/npm/v/stream-doctor.svg)](https://www.npmjs.com/package/stream-doctor)
[![CI](https://github.com/membraneframework/stream-doctor/actions/workflows/ci.yml/badge.svg)](https://github.com/membraneframework/stream-doctor/actions/workflows/ci.yml)

<p align="center">
  <img src="assets/frames_demo.webp" alt="stream-doctor passing against a healthy RTMP to HLS pipeline and failing against one that drops video frames" width="800">
</p>

<p align="center">
  <sub>Two runs of <a href="examples/frames.ts">examples/frames.ts</a>, recorded
  separately and shown side by side. The pipeline on the right drops 9 of
  every 45 video frames. A viewer of its output would notice the stutter, but
  not how much is lost. stream-doctor counts the missing frames and fails the
  test.</sub>
</p>

```ts
const viewer = await session.watch(hlsUrl);
const streamer = session.publish(rtmpUrl, { synthetic: {} });
await streamer.waitUntilLive();
// ... let it measure ...
const metrics = await viewer.stop();

expect(metrics.frames.video.missing.count).toBe(0);
expect(Math.abs(metrics.av_drift.drift_ms)).toBeLessThan(50);
expect(metrics.time_to_first_frame.ms).toBeLessThan(5000);
```

> **Early preview.** It covers RTMP in and HLS out today. The planned scope is
> described in [issue #1](https://github.com/membraneframework/stream-doctor/issues/1),
> and feedback is welcome in
> [discussion #16](https://github.com/membraneframework/stream-doctor/discussions/16).

## What it measures

| Metric | What it catches |
|---|---|
| `av_drift` | Audio and video out of sync, in milliseconds |
| `frames` | Video frames or audio lost, repeated or reordered |
| `time_to_first_frame` | A slow start, from publishing to the first segment being available |
| `availability_latency` | Delay between a frame being sent and being downloadable |
| `playlist_age` | A playlist that stops getting new segments |
| `playlist_requests` | Playlist reloads that fail, time out or respond slowly |
| `rtmp_publish` | An ingest that refuses or drops the RTMP publish |

Built on the [Membrane Framework](https://membrane.stream) and
[Boombox](https://hexdocs.pm/boombox).

The project consists of:

* the daemon, a Mix project in [`daemon/`](daemon/), see its
  [README](daemon/README.md) for building it from source,
* the SDKs in [`sdks/`](sdks/), currently only [TypeScript](sdks/ts/).

## Installation

Requires Node 20+.

```sh
npm install stream-doctor
```

The upcoming 0.2.0 is available as an alpha. Its API differs from 0.1.0 and
may still change before the final 0.2.0.

```sh
npm install stream-doctor@alpha
```

This installs the TypeScript SDK. The SDK talks to the daemon, which does the
actual streaming and measuring, so you also need to make sure it is available.
There are three ways to do that.

### Precompiled daemon

On macOS (Apple Silicon), Linux (x86_64) and Linux (arm64) the daemon binary
is downloaded automatically along with the package, as an optional dependency
on `@stream-doctor/<platform>`.

On macOS the daemon also needs OpenSSL 3 from Homebrew, linked into
Homebrew's `lib` directory:

```sh
brew install openssl@3
ln -sf "$(brew --prefix openssl@3)"/lib/lib{ssl,crypto}.3.dylib "$(brew --prefix)/lib/"
```

### Running the daemon from source

On other platforms, or to run the latest code, start the daemon from the Mix
project in [`daemon/`](daemon/). This needs Elixir 1.19+, see
[Running from source](daemon/README.md#running-from-source), then connect
with `session({ daemonUrl: "http://localhost:4040" })`.

### Building the daemon binary

To get a standalone executable like the precompiled ones, see
[Standalone binary](daemon/README.md#standalone-binary) and pass it with
`session({ binary })`.

## Getting started

Tests are written the same way you already write browser tests. A session
groups a streamer and any number of viewers, the streamer sends marked
media into your infrastructure, and each viewer collects metrics from the
playback URL your product exposes:

```ts
import * as stream_doc from "stream-doctor";

const session = await stream_doc.session(); // spawns the bundled daemon on a free port
const viewer = await session.addViewer(hlsUrl); // returns at once, then waits for the playlist

const streamer = session.startStreamer(rtmpUrl, { synthetic: {} }); // or { file: "clip.mp4" }
await streamer.waitUntilLive();
// ... let it measure ...
const metrics = await viewer.stop();

expect(metrics.desync.status).toBe("measured"); // any test runner's assertion
expect(metrics.time_to_first_frame.status).toBe("measured");

expect(metrics.desync.audio_ahead_ms.max).toBeLessThan(50);
expect(metrics.desync.audio_ahead_ms.min).toBeGreaterThan(-50);
expect(metrics.time_to_first_frame.value_ms).toBeLessThan(5000);
expect(metrics.frame_sequence.video.reordered.total_count).toBe(0);
expect(metrics.frame_sequence.video.missing.total_count).toBe(0);
expect(metrics.frame_sequence.video.duplicated.total_count).toBe(0);
expect(metrics.frame_sequence.audio.missing.total_count).toBe(0);
```

Adding the viewer before starting the streamer is what lets `time_to_first_frame` be measured: the
moment a segment becomes available leaves no trace to read afterwards, so a
viewer that joins a stream already running reports `missed_first_frame` instead of a number.

The stream carries markers in both audio and video that identify each moment
of the source. Because a viewer can recover the original position from what
it receives, it can measure exactly what the pipeline did to the stream.

A synthetic input needs no media of your own: the daemon generates both tracks
and marks them. `{ synthetic: {} }` gives 640x360 at 30 fps, 48 kHz mono AAC,
and a stream that never ends.

A `GET /streamer` reports the settings as the daemon resolved them, with every
default filled in, so a test can assert on what it actually got.

To try it against a local pipeline, start one of the examples (they need
ffmpeg and python3):

```sh
examples/working_infra.sh # a local RTMP -> HLS pipeline to measure against
```

Then run [`examples/frames.ts`](examples/frames.ts) against it with
`node examples/frames.ts`. It publishes a synthetic stream, so it needs no
media of your own, and it passes when no video frames are missing.
`examples/dropping_infra.sh` is the same pipeline with 9 of every 45 video
frames dropped, which the check should catch.

[`examples/desync.ts`](examples/desync.ts) checks the audio and video sync
the same way. It publishes an `.mp4` fixture, `test.mp4` in the current
directory by default, or the path given as the first argument. The repository
does not ship one, so bring any short file with both audio and video.
`examples/buggy_infra.sh` is the same pipeline with the audio delayed by
500 ms, which that check should catch.

`session()` spawns the daemon bundled with the npm package on a free port,
`session({ port })` picks the port and `session({ binary })` the executable.
To use a daemon you started yourself, pass `session({ daemonUrl: "http://..." })`,
then nothing is spawned.

## HTTP API

The TypeScript client above starts the binary for you. If you prefer to drive
it directly, it listens on port 4040 (`PORT` to change it) and speaks JSON:

* `POST /streamer` `{"input": {"synthetic": {}}, "rtmp_url": "rtmp://..."}` or
  `{"input": {"file": "clip.mp4"}, ...}`,
  `GET /streamer`, `DELETE /streamer`,
* `POST /viewers` `{"hls_url": "https://....m3u8"}`, `GET /viewers/:id`,
  `DELETE /viewers/:id`,
* `GET /status`.

Metrics collected by a viewer or the streamer are returned under `metrics`.

## Copyright and License

Copyright 2026, [Software Mansion](https://swmansion.com/?utm_source=git&utm_medium=readme&utm_campaign=stream_doctor)

[![Software Mansion](https://logo.swmansion.com/logo?color=white&variant=desktop&width=200&tag=membrane-github)](https://swmansion.com/?utm_source=git&utm_medium=readme&utm_campaign=stream_doctor)

Licensed under the [Apache License, Version 2.0](LICENSE)

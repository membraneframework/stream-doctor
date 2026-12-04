# stream-doctor

<p align="center">
  <img src="assets/demo.webp" alt="stream-doctor detecting a 500 ms audio delay in a buggy RTMP to HLS pipeline" width="800">
</p>

<p align="center">
  <sub>The demo runs an RTMP to HLS pipeline that delays the audio track by
  500 ms. A viewer of the output would notice that the lips are out of sync,
  but not by how much. stream-doctor measures the mismatch and reports its
  exact value.</sub>
</p>

[![npm](https://img.shields.io/npm/v/stream-doctor.svg)](https://www.npmjs.com/package/stream-doctor)
[![CI](https://github.com/membraneframework/stream-doctor/actions/workflows/ci.yml/badge.svg)](https://github.com/membraneframework/stream-doctor/actions/workflows/ci.yml)

Automated end-to-end testing for video infrastructure.

> **Status: early proof of concept.** This repository shows the core idea
> working on a single RTMP to HLS scenario with a handful of metrics. It is a
> preview of the approach, not a finished product.
> The planned scope, including a wider set of metrics,
> chaos testing (packet loss, bandwidth limits, jitter), more ingest and
> playback protocols, and SDKs for popular test runners, is described in
> [issue #1](https://github.com/membraneframework/stream-doctor/issues/1).
> Feedback on it is welcome.

> Join the conversation in
> [discussion #16](https://github.com/membraneframework/stream-doctor/discussions/16).

stream-doctor publishes a stream into your pipeline, watches what comes out the
other end and turns the comparison into metrics you can assert on. The goal is
that regressions in sync, latency, frame delivery or playback quality get
caught by CI, not by someone clicking through a list of manual checks before a
release.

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
groups a publisher and any number of viewers, the publisher streams marked
media into your infrastructure, and each viewer collects metrics from the
playback URL your product exposes:

```ts
import * as stream_doc from "stream-doctor";

const session = await stream_doc.session(); // spawns the bundled daemon on a free port
const viewer = await session.watch(hlsUrl); // returns at once, then waits for the playlist

const streamer = session.publish(rtmpUrl, { synthetic: {} }); // or { file: "clip.mp4" }
await streamer.waitUntilLive();
// ... let it measure ...
const metrics = await viewer.stop();

expect(metrics.av_drift.drift_ms).not.toBeNull(); // any test runner's assertion
expect(metrics.time_to_first_frame.status).toBe("measured");

expect(Math.abs(metrics.av_drift.drift_ms)).toBeLessThan(50);
expect(metrics.time_to_first_frame.ms).toBeLessThan(5000);
expect(metrics.frames.video.reordered.count).toBe(0);
expect(metrics.frames.video.missing.count).toBe(0);
expect(metrics.frames.video.duplicated.count).toBe(0);
expect(metrics.frames.audio.missing.count).toBe(0);
```

Watching before publishing is what lets `time_to_first_frame` be measured: the
moment a segment becomes available leaves no trace to read afterwards, so a
viewer that joins a stream already running reports `missed_first_frame` instead of a number.

The stream carries markers in both audio and video that identify each moment
of the source. Because a viewer can recover the original position from what
it receives, it can measure exactly what the pipeline did to the stream.

A synthetic source needs no media of your own: the daemon generates both tracks
and marks them. `{ synthetic: {} }` gives 640x360 at 30 fps, 48 kHz mono AAC,
and a stream that never ends. Every setting below is optional:

* `video`: `width` and `height` (even, 2..7680 and 2..4320; the frame-number
  bar needs at least 172x12, and a smaller frame fails once the stream
  starts), `fps` (1..240, or `[numerator, denominator]` for rates like
  `[30000, 1001]`), `gop_size` (defaults to two seconds' worth), `preset`
  (`ultrafast`, `superfast`, `veryfast`, `faster`, `fast`, `medium`, `slow`,
  `slower`, `veryslow` or `placebo`, defaults to `veryfast`), `tune` (`film`,
  `animation`, `grain`, `stillimage`, `fastdecode` or `zerolatency`, defaults
  to `zerolatency`), `profile` (`baseline`, `main`, `high`), `crf` (0..51) and
  `bitrate` in bit/s (1000..50000000, applied as whole kbit/s). Passing both
  `crf` and `bitrate` lets the bitrate win.
* `audio`: `sample_rate` (12000, 16000, 24000, 32000, 44100, 48000, 64000 or
  88200), `bitrate` in bit/s (8000..512000) and `profile` (`mpeg4_lc` or
  `mpeg2_lc`).
* `duration`: seconds to stream; omitted means it never ends.

A `GET /streamer` reports the settings as the daemon resolved them, with every
default filled in, so a test can assert on what it actually got.

To try it against a local pipeline, start one of the examples (they need
ffmpeg and python3):

```sh
examples/working_infra.sh # a local RTMP -> HLS pipeline to measure against
```

Then run a script like the one above against it, for example
[`examples/av_drift.ts`](examples/av_drift.ts) with `node examples/av_drift.ts`.
The example publishes an `.mp4` fixture, `test.mp4` in the current directory
by default, or the path given as the first argument. The repository does not
ship one, so bring any short file with both audio and video.
`examples/buggy_infra.sh` is the same pipeline with the audio delayed by
500 ms, which the check should catch.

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
  `DELETE /viewers/:id`. A viewer fails if the playlist lists no segment within
  2 minutes, `"playlist_timeout_ms"` changes that (`playlistTimeoutMs` in
  `session.watch(hlsUrl, { playlistTimeoutMs })`),
* `GET /status`.

Metrics collected by a viewer or the streamer are returned under `metrics`.

## Copyright and License

Copyright 2026, [Software Mansion](https://swmansion.com/?utm_source=git&utm_medium=readme&utm_campaign=stream_doctor)

[![Software Mansion](https://logo.swmansion.com/logo?color=white&variant=desktop&width=200&tag=membrane-github)](https://swmansion.com/?utm_source=git&utm_medium=readme&utm_campaign=stream_doctor)

Licensed under the [Apache License, Version 2.0](LICENSE)

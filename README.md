# stream-doctor

**Playwright for your streaming infrastructure.** 
stream-doctor allows you to define testing scenarios
for your streaming infrastructure. It publishes a
marked stream into your infrastructure, watches what comes out and reports
metrics you can assert on. Regressions in sync, latency or frame delivery then
fail in CI instead of waiting for a manual check before a release.

[![npm](https://img.shields.io/npm/v/stream-doctor.svg)](https://www.npmjs.com/package/stream-doctor)
[![API docs](https://img.shields.io/badge/docs-API%20reference-blue.svg)](https://docs.membrane.stream/stream-doctor/)
[![CI](https://github.com/membraneframework/stream-doctor/actions/workflows/ci.yml/badge.svg)](https://github.com/membraneframework/stream-doctor/actions/workflows/ci.yml)

<p align="center">
  <img src="assets/frames_demo.webp" alt="stream-doctor passing against a healthy RTMP to HLS setup and failing against one that drops video frames" width="800">
</p>

<p align="center">
  <sub>Two runs of <a href="examples/frames.ts">examples/frames.ts</a>, shown
  side by side. The setup on the right drops a fifth of the video frames.
  stream-doctor counts the missing frames and fails the test.</sub>
</p>

```ts
const viewer = await session.addViewer(hlsUrl);
const streamer = session.startStreamer(rtmpUrl, { synthetic: {} });
await streamer.waitUntilLive();
// ... let it measure ...
const metrics = await viewer.stop();

expect(metrics.frame_sequence.video.missing.total_count).toBe(0);
expect(Math.abs(metrics.stream_desync.audio_ahead_ms.median)).toBeLessThan(50);
expect(metrics.time_to_first_frame.value_ms).toBeLessThan(5000);
```

Today it takes RTMP or RTMPS in and HLS out, with H.264 video and AAC audio.
What is planned is in the
[Backlog milestone](https://github.com/membraneframework/stream-doctor/milestone/2).
Tell us how you test your infrastructure today in
[discussion #16](https://github.com/membraneframework/stream-doctor/discussions/16).

## What it measures

| Report | From | What it shows |
|---|---|---|
| `stream_desync` | Viewer | Audio and video out of sync |
| `frame_sequence` | Viewer | Video or audio frames missing, duplicated or reordered |
| `time_to_first_frame` | Viewer | A slow start, from the streamer starting to the playlist listing its first segment |
| `availability_latency` | Viewer | A long delay between sending a frame and the playlist listing its segment |
| `playlist_age` | Viewer | A playlist that stops getting new segments |
| `playlist_requests` | Viewer | Playlist reloads that fail, time out or respond slowly |
| `content` | Viewer | A black picture or silent audio |
| `playlist` | Viewer | The playlist's variants and their tracks |
| `rtmp_publish` | Streamer | An ingest that refuses or drops the RTMP publish |

<details>
<summary>The viewer metrics from the frame dropping run above</summary>

Each `events` list keeps the 10 newest. An audio frame is one 90 ms marker.

```json
{
  "stream_desync": {
    "status": "measured",
    "audio_ahead_ms": {
      "max": 11, "min": -19, "median": -19, "avg": -18.9, "std_dev": 1.8,
      "recent": [-19, -19, -19, -19, -19, -19, -19, -19, -19, -19]
    },
    "video_frame_duration_ms": 33
  },
  "time_to_first_frame": {"status": "measured", "value_ms": 3849},
  "frame_sequence": {
    "status": "measured",
    "method": "markers",
    "audio": {
      "duplicated": {
        "total_count": 2, "max_repeated": 1,
        "events": [
          {"count": 1, "frame": 0}, {"count": 1, "frame": 321}
        ]
      },
      "missing": {
        "total_count": 12, "max_in_a_row": 1,
        "events": [
          {"count": 1, "frame": 154}, {"count": 1, "frame": 160}, {"count": 1, "frame": 192},
          {"count": 1, "frame": 288}, {"count": 1, "frame": 320}, {"count": 1, "frame": 384},
          {"count": 1, "frame": 480}, {"count": 1, "frame": 538}, {"count": 1, "frame": 544},
          {"count": 1, "frame": 576}
        ]
      },
      "reordered": {"events": [], "total_count": 0, "max_depth": 0}
    },
    "video": {
      "duplicated": {"events": [], "total_count": 0, "max_repeated": 0},
      "missing": {
        "total_count": 110, "max_in_a_row": 20,
        "events": [
          {"count": 20, "frame": 30}, {"count": 5, "frame": 85}, {"count": 5, "frame": 120},
          {"count": 20, "frame": 180}, {"count": 5, "frame": 235}, {"count": 5, "frame": 270},
          {"count": 20, "frame": 330}, {"count": 5, "frame": 385}, {"count": 5, "frame": 420},
          {"count": 20, "frame": 480}
        ]
      },
      "reordered": {"events": [], "total_count": 0, "max_depth": 0}
    }
  },
  "availability_latency": {
    "status": "measured",
    "latency_ms": {
      "max": 2046, "min": 903, "median": 1521, "avg": 1455.5, "std_dev": 425.9,
      "recent": [1521, 1165, 1144, 1954, 903, 2046]
    }
  },
  "playlist_requests": {
    "status": "measured",
    "requests": 8,
    "timeouts": 0,
    "failed": 0,
    "http_statuses": {"200": 8},
    "response_ms": {
      "max": 3, "min": 1, "median": 2, "avg": 2, "std_dev": 0.7,
      "recent": [2, 2, 3, 1, 2, 2, 3, 1]
    }
  },
  "playlist_age": {
    "status": "measured",
    "stale": 0,
    "age_ms": {
      "max": 3477, "min": 1283, "median": 2641, "avg": 2583.5, "std_dev": 757.1,
      "recent": [2641, 2311, 2312, 3477, 1283, 3477]
    },
    "current_age_ms": 0,
    "target_duration_ms": 3000
  },
  "content": {
    "status": "measured",
    "audio": {
      "silence": {
        "events": [],
        "duration_ms": {
          "max": null, "min": null, "total": 0, "median": null, "avg": null, "std_dev": null
        }
      }
    },
    "video": {
      "black": {
        "events": [],
        "duration_ms": {
          "max": null, "min": null, "total": 0, "median": null, "avg": null, "std_dev": null
        }
      }
    }
  }
}
```

</details>

## How it works

```mermaid
block-beta
  columns 7
  S["Streamer"] space:2 P["Your infrastructure"] space:2 V["Viewers"]
  space:7
  space:3 M(["Metrics"]) space:3
  S -- "marked audio and video" --> P
  P --> V
  S -.-> M
  V -.-> M
```

The stream carries markers in both audio and video that identify each moment
of the source. Because a viewer can recover the original position from what
it receives, it can measure exactly what the infrastructure did to the stream.
Built on the [Membrane Framework](https://membrane.stream).

What is supported today:

| | |
| --- | --- |
| Into your infrastructure | RTMP and RTMPS. For any other way in, write a marked MP4 file with [`writeMarkedFile`](https://docs.membrane.stream/stream-doctor/functions/writeMarkedFile.html) and publish it yourself, for example over SRT with FFmpeg |
| Out of your infrastructure | HLS with MPEG-TS or CMAF segments, rfead by the daemon or played in a real browser through Playwright |
| Codecs | H.264 video and AAC audio |

## Installation

Requires Node 20+.

```sh
npm install stream-doctor@alpha
```

This installs the TypeScript SDK. The SDK talks to the daemon, which does the
streaming and measuring. This README describes the 0.2.0 alpha, whose API
differs from 0.1.0 and may still change.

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

### Daemon from source

On other platforms, or to run the latest code, either
[run the daemon from source](daemon/README.md#running-from-source) and connect
with `session({ daemonUrl: "http://localhost:4040" })`, or
[build a standalone binary](daemon/README.md#standalone-binary) and pass it
with `session({ binary })`.

## Getting started

A session groups one streamer and any number of viewers. The streamer sends
marked media into your infrastructure and each viewer collects metrics from an
HLS URL:

```ts
import * as stream_doc from "stream-doctor";

const session = await stream_doc.session(); // spawns the bundled daemon on a free port, or pass { port }
const viewer = await session.addViewer(hlsUrl); // returns at once, the daemon then waits for the playlist

const streamer = session.startStreamer(rtmpUrl, { synthetic: {} }); // or { file: "clip.mp4" }
await streamer.waitUntilLive();
// ... let it measure ...
const metrics = await viewer.stop();
await session.close(); // stops the daemon it spawned

expect(metrics.stream_desync.status).toBe("measured"); // any test runner's assertion
expect(metrics.stream_desync.audio_ahead_ms.max).toBeLessThan(50);
expect(metrics.frame_sequence.video.missing.total_count).toBe(0);
```

Every metric is optional in the types and its values are `null` until
measured, so strict TypeScript needs `?.` or `!`, as in the examples.

Add the viewer before starting the streamer. A viewer added after the streamer
cannot measure `time_to_first_frame` and reports `missed_first_frame`. 
When something else publishes the stream (e.g. you publish the file from `writeMarkedFile` yourself with FFmpeg), 
pass `addViewer(hlsUrl, { externalStreamer: true })`.
Please note that some metrics (`time_to_first_frame`, `availability_latency` and `player_latency`) are then not measured. 

`{ synthetic: {} }` makes the daemon generate and mark both tracks: 640x360 at
30 fps, 48 kHz mono AAC, never ending. `streamer.status()` reports the input
as the daemon resolved it, with every default filled in.

`{ file: "clip.mp4" }` takes an MP4 with H.264 and AAC audio.
The file is not sent as it is as the daemon draws the marker bar on its video,
mixes its audio with the marker tones, and encodes both again as H.264 and
mono 48 kHz AAC. The encoder settings are fixed for a file (yet, see: #121).

To try it against a local setup, clone the repository and start one of the
examples (they need ffmpeg and python3):

```sh
npm install --no-save stream-doctor@alpha # the examples import the package
examples/working_infra.sh # a local RTMP -> HLS setup to measure against
```

Then, in a second terminal, run `node examples/frames.ts` (Node 22.18+ runs
TypeScript directly). It is a `node:test` test that passes when no video
frames are missing. Against `examples/dropping_infra.sh`, which drops a fifth
of the video frames, it fails.

[`examples/desync.ts`](examples/desync.ts) tests audio and video sync the same
way. It fails against `examples/buggy_infra.sh`, which delays the audio by
500 ms.

[`examples/player_latency.ts`](examples/player_latency.ts) measures how long
frames take from the streamer to being shown in a browser. It needs Google
Chrome and Playwright (`npm i playwright`).

Every function, option and metric is described in the
[API reference](https://docs.membrane.stream/stream-doctor/).

## Running in CI

The daemon binary arrives with the npm package, so a job only has to bring
your infrastructure up and run the tests:

```yaml
jobs:
  stream:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-node@v4
        with:
          node-version: 24
      - run: npm ci
      - run: |
          ./start_infra.sh & # whatever starts your RTMP ingest and HLS output
          curl -s --retry 10 --retry-connrefused -o /dev/null http://127.0.0.1:8123/ # wait until it serves
          node --test
```

This repository runs its own examples the same way, with a daemon built from
source. See the `examples` job in [`ci.yml`](.github/workflows/ci.yml).

## HTTP API

The daemon speaks JSON on 127.0.0.1:4040 (`STREAM_DOCTOR_HOST` and `PORT` to
change them), so you can drive it without the SDK. The endpoints are listed in
the [daemon README](daemon/README.md#http-api).

## Copyright and License

Copyright 2026, [Software Mansion](https://swmansion.com/?utm_source=git&utm_medium=readme&utm_campaign=stream_doctor)

[![Software Mansion](https://logo.swmansion.com/logo?color=white&variant=desktop&width=200&tag=membrane-github)](https://swmansion.com/?utm_source=git&utm_medium=readme&utm_campaign=stream_doctor)

Licensed under the [Apache License, Version 2.0](LICENSE)

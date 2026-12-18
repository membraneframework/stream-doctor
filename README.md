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
  separately and shown side by side. The pipeline on the right drops a fifth
  of the video frames, in freezes of uneven length. A viewer of its output would notice the stutter, but
  not how much is lost. stream-doctor counts the missing frames and fails the
  test.</sub>
</p>

```ts
const viewer = await session.addViewer(hlsUrl);
const streamer = session.startStreamer(rtmpUrl, { synthetic: {} });
await streamer.waitUntilLive();
// ... let it measure ...
const metrics = await viewer.stop();

expect(metrics.frame_sequence.video.missing.total_count).toBe(0);
expect(Math.abs(metrics.desync.audio_ahead_ms.median)).toBeLessThan(50);
expect(metrics.time_to_first_frame.value_ms).toBeLessThan(5000);
```

> **Early preview.** It covers RTMP in and HLS out today. The planned scope is
> described in [issue #1](https://github.com/membraneframework/stream-doctor/issues/1),
> and feedback is welcome in
> [discussion #16](https://github.com/membraneframework/stream-doctor/discussions/16).

## What it measures

| Metric | What it catches |
|---|---|
| `desync` | Audio and video out of sync, in milliseconds |
| `frame_sequence` | Video frames or audio lost, repeated or reordered |
| `time_to_first_frame` | A slow start, from publishing to the first segment being available |
| `availability_latency` | Delay between a frame being sent and being downloadable |
| `playlist_age` | A playlist that stops getting new segments |
| `playlist_requests` | Playlist reloads that fail, time out or respond slowly |
| `content` | A black picture or silent audio |
| `rtmp_publish` | An ingest that refuses or drops the RTMP publish |

<details>
<summary>The metrics from the frame dropping run above</summary>

```json
{
  "desync": {
    "status": "measured",
    "audio_ahead_ms": {
      "max": 11,
      "min": -19,
      "median": -19,
      "avg": -18.9,
      "std_dev": 1.8,
      "recent": [
        -19,
        -19,
        -19,
        -19,
        -19,
        -19,
        -19,
        -19,
        -19,
        -19
      ]
    },
    "video_frame_duration_ms": 33
  },
  "time_to_first_frame": {
    "status": "measured",
    "value_ms": 3849
  },
  "frame_sequence": {
    "status": "measured",
    "method": "markers",
    "audio": {
      "duplicated": {
        "events": [
          {
            "count": 1,
            "frame": 0
          },
          {
            "count": 1,
            "frame": 321
          }
        ],
        "total_count": 2,
        "max_repeated": 1
      },
      "missing": {
        "events": [
          {
            "count": 1,
            "frame": 154
          },
          {
            "count": 1,
            "frame": 160
          },
          {
            "count": 1,
            "frame": 192
          },
          {
            "count": 1,
            "frame": 288
          },
          {
            "count": 1,
            "frame": 320
          },
          {
            "count": 1,
            "frame": 384
          },
          {
            "count": 1,
            "frame": 480
          },
          {
            "count": 1,
            "frame": 538
          },
          {
            "count": 1,
            "frame": 544
          },
          {
            "count": 1,
            "frame": 576
          }
        ],
        "total_count": 12,
        "max_in_a_row": 1
      },
      "reordered": {
        "events": [],
        "total_count": 0,
        "max_depth": 0
      }
    },
    "video": {
      "duplicated": {
        "events": [],
        "total_count": 0,
        "max_repeated": 0
      },
      "missing": {
        "events": [
          {
            "count": 20,
            "frame": 30
          },
          {
            "count": 5,
            "frame": 85
          },
          {
            "count": 5,
            "frame": 120
          },
          {
            "count": 20,
            "frame": 180
          },
          {
            "count": 5,
            "frame": 235
          },
          {
            "count": 5,
            "frame": 270
          },
          {
            "count": 20,
            "frame": 330
          },
          {
            "count": 5,
            "frame": 385
          },
          {
            "count": 5,
            "frame": 420
          },
          {
            "count": 20,
            "frame": 480
          }
        ],
        "total_count": 110,
        "max_in_a_row": 20
      },
      "reordered": {
        "events": [],
        "total_count": 0,
        "max_depth": 0
      }
    }
  },
  "availability_latency": {
    "status": "measured",
    "latency_ms": {
      "max": 2046,
      "min": 903,
      "median": 1521,
      "avg": 1455.5,
      "std_dev": 425.9,
      "recent": [
        1521,
        1165,
        1144,
        1954,
        903,
        2046
      ]
    }
  },
  "playlist_requests": {
    "status": "measured",
    "requests": 8,
    "timeouts": 0,
    "failed": 0,
    "http_statuses": {
      "200": 8
    },
    "response_ms": {
      "max": 3,
      "min": 1,
      "median": 2,
      "avg": 2,
      "std_dev": 0.7,
      "recent": [
        2,
        2,
        3,
        1,
        2,
        2,
        3,
        1
      ]
    }
  },
  "playlist_age": {
    "status": "measured",
    "stale": 0,
    "age_ms": {
      "max": 3477,
      "min": 1283,
      "median": 2641,
      "avg": 2583.5,
      "std_dev": 757.1,
      "recent": [
        2641,
        2311,
        2312,
        3477,
        1283,
        3477
      ]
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
          "max": null,
          "min": null,
          "total": 0,
          "median": null,
          "avg": null,
          "std_dev": null
        }
      }
    },
    "video": {
      "black": {
        "events": [],
        "duration_ms": {
          "max": null,
          "min": null,
          "total": 0,
          "median": null,
          "avg": null,
          "std_dev": null
        }
      }
    }
  }
}
```

</details>

## How it works

```mermaid
flowchart LR
  S[streamer] -- "RTMP, marked audio and video" --> P[your pipeline]
  P -- HLS --> V[viewers]
  V --> M[metrics]
```

The stream carries markers in both audio and video that identify each moment
of the source. Because a viewer can recover the original position from what
it receives, it can measure exactly what the pipeline did to the stream.

Built on the [Membrane Framework](https://membrane.stream).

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

A synthetic input needs no media of your own: the daemon generates both tracks
and marks them. `{ synthetic: {} }` gives 640x360 at 30 fps, 48 kHz mono AAC,
and a stream that never ends.

A `GET /streamer` reports the settings as the daemon resolved them, with every
default filled in, so a test can assert on what it actually got.

To try it against a local pipeline, clone the repository and start one of the
examples (they need ffmpeg and python3):

```sh
npm install --no-save stream-doctor # the examples import the package
examples/working_infra.sh # a local RTMP -> HLS pipeline to measure against
```

Then, in a second terminal, run [`examples/frames.ts`](examples/frames.ts)
against it with `node examples/frames.ts` (Node 22.18+ runs TypeScript
directly). It is a `node:test` test that publishes a synthetic stream, so it
needs no media of your own, and it passes when no video frames are missing.
`examples/dropping_infra.sh` is the same pipeline with a fifth of the video
frames dropped, in freezes of uneven length, which fails the test.

[`examples/desync.ts`](examples/desync.ts) tests the audio and video sync the
same way. `examples/buggy_infra.sh` is the same pipeline with the audio
delayed by 500 ms, which fails that test.

`session()` spawns the daemon bundled with the npm package on a free port,
`session({ port })` picks the port and `session({ binary })` the executable.
To use a daemon you started yourself, pass `session({ daemonUrl: "http://..." })`,
then nothing is spawned.

## Running in CI

The daemon binary arrives with the npm package, so a job only has to bring
your pipeline up and run the tests:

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
          ./start_pipeline.sh & # whatever starts your RTMP ingest and HLS output
          curl -s --retry 10 --retry-connrefused -o /dev/null http://127.0.0.1:8123/ # wait until it serves
          node --test
```

This repository runs its own examples that way, see the `examples` job in
[`ci.yml`](.github/workflows/ci.yml).

## HTTP API

The TypeScript client above starts the binary for you. If you prefer to drive
it directly, it listens on 127.0.0.1, port 4040 (`STREAM_DOCTOR_HOST` and `PORT` to change
them) and speaks JSON:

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

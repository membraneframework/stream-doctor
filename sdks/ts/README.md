# stream-doctor

stream-doctor is a testing tool for streaming infrastructure, like Playwright
but for streams. It publishes a marked stream into your infrastructure,
watches what comes out and reports metrics you can assert on, such as sync,
latency and missing frames. Today it publishes H.264 and AAC over RTMP or
RTMPS and watches HLS, read by the daemon or played in a real browser.

```sh
npm install stream-doctor@alpha
```

This is the TypeScript client. The daemon binary comes with it, as an optional
dependency on `@stream-doctor/<platform>`.

```ts
import * as stream_doc from "stream-doctor";

const session = await stream_doc.session();
const viewer = await session.addViewer(hlsUrl);

const streamer = session.startStreamer(rtmpUrl, { synthetic: {} }); // or { file: "clip.mp4" }
await streamer.waitUntilLive();
// ... let it measure ...
const metrics = await viewer.stop();
await session.close();

expect(metrics.frame_sequence.video.missing.total_count).toBe(0);
expect(metrics.stream_desync.audio_ahead_ms.max).toBeLessThan(50);
```

The [repository README](https://github.com/membraneframework/stream-doctor#readme)
is the guide:

* [Getting started](https://github.com/membraneframework/stream-doctor#getting-started)
* [What it measures](https://github.com/membraneframework/stream-doctor#what-it-measures)
* [Running in CI](https://github.com/membraneframework/stream-doctor#running-in-ci)
* [API reference](https://docs.membrane.stream/stream-doctor/)

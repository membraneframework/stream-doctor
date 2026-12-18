# stream-doctor

Automated end-to-end testing for video infrastructure: publish a stream into
your pipeline, watch what comes out the other end and assert on the metrics.
An early preview, it covers RTMP in and HLS out today.

This is the TypeScript client for the stream-doctor daemon. It brings the
daemon binary along, as an optional dependency on `@stream-doctor/<platform>`.
Setup, usage and the roadmap are described in the
[stream-doctor repository](https://github.com/membraneframework/stream-doctor).

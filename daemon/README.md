# stream-doctor daemon

The Mix project behind the `stream-doctor` binary. See the
[root README](../README.md) for what it does and how to use it.

## Running from source

Needs Elixir 1.19+ and a Rust toolchain.

```sh
mix deps.get
mix run --no-halt
```

This starts the daemon on port 4040 (`PORT` to change it). A viewer pipeline
that crashes is started again up to 5 times, 1000 ms apart (`VIEWER_RESTARTS`
and `VIEWER_RESTART_DELAY_MS` to change it). Connect with
`session({ daemonUrl: "http://localhost:4040" })` from the TypeScript SDK,
so no binary is needed for development.

## HTTP API

The daemon speaks JSON on 127.0.0.1:4040 (`STREAM_DOCTOR_HOST` and `PORT` to
change them). The TypeScript SDK is a thin client of these endpoints:

| Endpoint | Body | Responds with |
| --- | --- | --- |
| `POST /streamer` | `{"input": {"synthetic": {}}, "rtmp_url": "rtmp://..."}` or `{"input": {"file": "clip.mp4"}, ...}` | `201` and the streamer, `409` when one is already running |
| `GET /streamer` | | `200` and the streamer |
| `DELETE /streamer` | | `200` and the stopped streamer |
| `POST /viewers` | `{"hls_url": "https://....m3u8"}`, with `"external_streamer": true` when something else publishes the stream | `201` and the viewer |
| `GET /viewers/:id` | | `200` and the viewer |
| `DELETE /viewers/:id` | | `200` and the stopped viewer, with its final metrics |
| `POST /viewers/:id/player_marker` | `{"track": "video", "number": 42, "media_time_ms": 1400}`, optionally `"at_ms"` in Unix epoch milliseconds | `202` |
| `POST /files` | `{"input": {"synthetic": {"duration": 10}}}` or `{"input": {"file": "clip.mp4"}}` | `200` and a marked MP4, `429` when too many files are being written |
| `GET /status` | | `200` and `{"streamer": ..., "viewers": [...]}` |

A body that does not fit gets a `400`, an unknown viewer or a streamer that was
never started gets a `404`. Both carry `{"error": "..."}`.

```sh
curl -X POST localhost:4040/viewers -H 'content-type: application/json' \
  -d '{"hls_url": "http://127.0.0.1:8123/live/index.m3u8"}'
```

```json
{
  "id": "...",
  "hls_url": "http://127.0.0.1:8123/live/index.m3u8",
  "status": "waiting_for_playlist",
  "error": null,
  "playlist": null,
  "metrics": { "stream_desync": { "status": "waiting", "...": "..." } }
}
```

The streamer, the viewer and everything under `metrics` have the shapes of
[`StreamerStatus`](https://docs.membrane.stream/stream-doctor/interfaces/StreamerStatus.html),
[`ViewerStatus`](https://docs.membrane.stream/stream-doctor/interfaces/ViewerStatus.html)
and [`Metrics`](https://docs.membrane.stream/stream-doctor/interfaces/Metrics.html)
in the SDK reference.

## Standalone binary

`mix release` wraps the app with [Burrito](https://github.com/burrito-elixir/burrito)
into a single executable for the current machine, the same one the npm
packages ship. Pass it with `session({ binary: ... })`, or start
it by hand with `PORT=4040 burrito_out/stream_doctor_<target>` and connect with
`session({ daemonUrl: "http://localhost:4040" })`, where the target is
`macos_arm`, `linux_arm` or `linux_x86` (see `mix.exs`).

Building needs Elixir and Zig 0.16.0 on the PATH. If Burrito has no prebuilt
ERTS for your OTP version or platform, run `rel/pack_host_erts.sh` once first.
It packs the host's own ERTS into the layout Burrito expects.

The Membrane plugins share one FFmpeg bundle through symlinks, which Burrito
cannot store. A release step (`Symlinks` in `mix.exs`) records them and
`rel/burrito_plugin/symlinks.zig` recreates them when the binary first unpacks
itself, into `~/Library/Application Support/.burrito` on macOS and
`$XDG_DATA_HOME/.burrito` (default `~/.local/share/.burrito`) on Linux.

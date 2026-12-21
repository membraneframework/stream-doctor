defmodule StreamDoctor.Api do
  @moduledoc """
  JSON API, listens on `STREAM_DOCTOR_HOST` (default 127.0.0.1) and `PORT` (default 4040).

    * `POST/GET/DELETE /streamer` - `{"input", "rtmp_url"}`
    * `POST /viewers` - `{"hls_url"}`, optionally `"external_streamer"` (boolean)
    * `GET/DELETE /viewers/:id`
    * `POST /files` - `{"input"}`, responds with a marked MP4
    * `POST /viewers/:id/browser_frame` - `{"frame_number", "at_ms"}`
    * `POST /viewers/:id/browser_marker` - `{"track", "number", "media_time_ms"}`
    * `GET /status`
  """

  use Plug.Router

  alias StreamDoctor.Server

  plug(:match)
  plug(Plug.Parsers, parsers: [:json], json_decoder: JSON)
  plug(:dispatch)

  post "/streamer" do
    case conn.body_params do
      %{"input" => input, "rtmp_url" => rtmp_url} ->
        case Server.start_streamer(input, rtmp_url) do
          {:ok, streamer} ->
            send_json(conn, 201, streamer)

          {:error, :already_streaming} ->
            send_json(conn, 409, %{error: "streamer already running - DELETE /streamer first"})

          {:error, {:invalid_input, reason}} ->
            send_json(conn, 400, %{error: reason})
        end

      _params ->
        send_json(conn, 400, %{error: ~s(expected body {"input": {...}, "rtmp_url": "..."})})
    end
  end

  get "/streamer" do
    case Server.streamer() do
      {:ok, streamer} -> send_json(conn, 200, streamer)
      {:error, :not_found} -> send_json(conn, 404, %{error: "no streamer started"})
    end
  end

  delete "/streamer" do
    case Server.stop_streamer() do
      {:ok, streamer} -> send_json(conn, 200, streamer)
      {:error, :not_found} -> send_json(conn, 404, %{error: "no streamer started"})
    end
  end

  post "/viewers" do
    case conn.body_params do
      %{"hls_url" => hls_url} = params ->
        case Map.get(params, "external_streamer", false) do
          external when is_boolean(external) ->
            {:ok, viewer} = Server.start_viewer(hls_url, external_streamer: external)
            send_json(conn, 201, viewer)

          _not_a_boolean ->
            send_json(conn, 400, viewers_body_error())
        end

      _params ->
        send_json(conn, 400, viewers_body_error())
    end
  end

  get "/viewers/:id" do
    case Server.viewer(id) do
      {:ok, viewer} -> send_json(conn, 200, viewer)
      {:error, :not_found} -> send_json(conn, 404, %{error: "no viewer #{id}"})
    end
  end

  delete "/viewers/:id" do
    case Server.stop_viewer(id) do
      {:ok, viewer} -> send_json(conn, 200, viewer)
      {:error, :not_found} -> send_json(conn, 404, %{error: "no viewer #{id}"})
    end
  end

  post "/files" do
    case conn.body_params do
      %{"input" => input} ->
        path = Path.join(System.tmp_dir!(), "stream_doctor-#{UUID.uuid4()}.mp4")

        try do
          case Server.write_file(input, path) do
            :ok ->
              conn |> put_resp_content_type("video/mp4", nil) |> send_file(200, path)

            {:error, {:invalid_input, reason}} ->
              send_json(conn, 400, %{error: reason})

            {:error, :too_many_files} ->
              send_json(conn, 429, %{error: "too many files are being written, retry later"})

            {:error, reason} ->
              send_json(conn, 500, %{error: reason})
          end
        after
          File.rm(path)
        end

      _params ->
        send_json(conn, 400, %{error: ~s(expected body {"input": {...}})})
    end
  end

  post "/viewers/:id/browser_frame" do
    with %{"frame_number" => frame_number, "at_ms" => at_ms}
         when is_integer(frame_number) and frame_number >= 0 and is_integer(at_ms) <-
           conn.body_params,
         at_ms = at_ms - System.os_time(:millisecond) + StreamDoctor.Metric.now_ms(),
         :ok <- Server.browser_event(id, {:browser_frame_shown, frame_number, at_ms}) do
      send_json(conn, 202, %{})
    else
      {:error, :not_found} ->
        send_json(conn, 404, %{error: "no viewer #{id}"})

      _params ->
        send_json(conn, 400, %{
          error: ~s(expected body {"frame_number": <non-negative integer>, "at_ms": <integer>})
        })
    end
  end

  post "/viewers/:id/browser_marker" do
    with %{"track" => track, "number" => number, "media_time_ms" => media_time_ms}
         when track in ["video", "audio"] and is_integer(number) and number >= 0 and
                is_number(media_time_ms) <- conn.body_params,
         event = {:browser_marker_played, String.to_atom(track), number, media_time_ms},
         :ok <- Server.browser_event(id, event) do
      send_json(conn, 202, %{})
    else
      {:error, :not_found} ->
        send_json(conn, 404, %{error: "no viewer #{id}"})

      _params ->
        send_json(conn, 400, %{
          error:
            ~s(expected body {"track": "video"|"audio", "number": <non-negative integer>, "media_time_ms": <number>})
        })
    end
  end

  get "/status" do
    send_json(conn, 200, Server.status())
  end

  match _ do
    send_json(conn, 404, %{error: "no such endpoint"})
  end

  defp viewers_body_error do
    %{
      error:
        ~s(expected body {"hls_url": "...", "external_streamer": true|false}, the latter optional)
    }
  end

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(body))
  end
end

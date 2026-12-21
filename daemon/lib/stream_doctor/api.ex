defmodule StreamDoctor.Api do
  @moduledoc """
  JSON API, listens on `STREAM_DOCTOR_HOST` (default 127.0.0.1) and `PORT` (default 4040).

    * `POST/GET/DELETE /streamer` - `{"input", "rtmp_url"}`, multipart with a `file` part for a file input
    * `POST /viewers` - `{"hls_url"}`, optionally `"external_streamer"` (boolean)
    * `GET/DELETE /viewers/:id`
    * `POST /files` - `{"input"}` (or multipart like `/streamer`), responds with a marked MP4
    * `POST /viewers/:id/player_marker` - `{"track", "number", "media_time_ms"}`, optionally `"at_ms"`
    * `GET /status`
  """

  use Plug.Router

  alias StreamDoctor.Server

  @max_upload_bytes Application.compile_env!(:stream_doctor, :max_upload_bytes)

  plug(:match)

  plug(Plug.Parsers,
    parsers: [:json, {:multipart, length: @max_upload_bytes}],
    json_decoder: JSON
  )

  plug(:dispatch)

  post "/streamer" do
    case input_params(conn) do
      {:ok, %{"input" => input, "rtmp_url" => rtmp_url}, upload} ->
        case Server.start_streamer(input, rtmp_url, upload) do
          {:ok, streamer} ->
            send_json(conn, 201, streamer)

          {:error, :already_streaming} ->
            send_json(conn, 409, %{error: "streamer already running - DELETE /streamer first"})

          {:error, {:invalid_input, reason}} ->
            send_json(conn, 400, %{error: reason})
        end

      {:error, reason} ->
        send_json(conn, 400, %{error: reason})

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
    case input_params(conn) do
      {:ok, %{"input" => input}, upload} ->
        path = Path.join(System.tmp_dir!(), "stream_doctor-#{UUID.uuid4()}.mp4")

        try do
          case Server.write_file(input, path, upload) do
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

      {:error, reason} ->
        send_json(conn, 400, %{error: reason})

      _params ->
        send_json(conn, 400, %{error: ~s(expected body {"input": {...}})})
    end
  end

  post "/viewers/:id/player_marker" do
    with %{"track" => track, "number" => number, "media_time_ms" => media_time_ms} = params
         when track in ["video", "audio"] and is_integer(number) and number >= 0 and
                is_number(media_time_ms) <- conn.body_params,
         at_ms when is_integer(at_ms) or is_nil(at_ms) <- params["at_ms"],
         at_ms = at_ms && at_ms - System.os_time(:millisecond) + StreamDoctor.Metric.now_ms(),
         event = {:player_marker_played, String.to_atom(track), number, media_time_ms, at_ms},
         :ok <- Server.player_event(id, event) do
      send_json(conn, 202, %{})
    else
      {:error, :not_found} ->
        send_json(conn, 404, %{error: "no viewer #{id}"})

      _params ->
        send_json(conn, 400, %{
          error:
            ~s(expected body {"track": "video"|"audio", "number": <non-negative integer>, "media_time_ms": <number>, "at_ms": <integer>}, the latter optional)
        })
    end
  end

  get "/status" do
    send_json(conn, 200, Server.status())
  end

  match _ do
    send_json(conn, 404, %{error: "no such endpoint"})
  end

  defp input_params(%{body_params: %{"input" => input} = params}) when is_binary(input) do
    case JSON.decode(input) do
      {:ok, decoded} -> {:ok, %{params | "input" => decoded}, upload_path(params)}
      {:error, _reason} -> {:error, "input is not valid JSON"}
    end
  end

  defp input_params(%{body_params: params}), do: {:ok, params, upload_path(params)}

  defp upload_path(%{"file" => %Plug.Upload{path: path}}), do: path
  defp upload_path(_params), do: nil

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

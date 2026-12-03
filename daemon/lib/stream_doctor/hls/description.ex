defmodule StreamDoctor.HLS.Description do
  @moduledoc """
  Reads the metadata an HLS stream declares about itself in its playlists.
  """

  alias ExM3U8.Tags
  alias StreamDoctor.HLS.Codecs

  @receive_timeout 5_000
  @undeclared %{
    bandwidth: nil,
    average_bandwidth: nil,
    resolution: nil,
    frame_rate: nil,
    name: nil,
    codecs: nil
  }
  @no_media %{container: nil, sample: nil, playlist_type: :unknown}

  @type variant :: %{
          id: non_neg_integer(),
          uri: String.t() | nil,
          bandwidth: non_neg_integer() | nil,
          average_bandwidth: non_neg_integer() | nil,
          resolution: %{width: pos_integer(), height: pos_integer()} | nil,
          frame_rate: float() | nil,
          name: String.t() | nil,
          codecs: String.t() | nil,
          tracks: [Codecs.track()] | :unknown,
          container: :cmaf | :mpeg_ts | nil,
          playlist_type: :live | :event | :vod | :unknown
        }

  @spec variants(String.t()) :: {:ok, [variant()]} | {:error, String.t()}
  def variants(url) do
    with {:ok, playlist} <- fetch(url) do
      parse_variants(playlist, url)
    end
  end

  defp parse_variants(playlist, url) do
    with {:ok, %{items: items}} <- ExM3U8.deserialize_multivariant_playlist(playlist, []) do
      items
      |> Enum.filter(&match?(%Tags.Stream{}, &1))
      |> Enum.with_index(&variant(&1, &2, url, items))
      |> case do
        [] -> {:ok, [sole_variant(playlist, url)]}
        variants -> {:ok, variants}
      end
    end
  end

  defp sole_variant(playlist, url) do
    media = media_of(playlist, url)

    Map.merge(@undeclared, %{
      id: 0,
      uri: url,
      tracks: read_tracks_from_container([media]),
      container: media.container,
      playlist_type: media.playlist_type
    })
  end

  defp variant(stream, index, base, items) do
    url = resolve(base, stream.uri)
    media = media(url)

    tracks =
      cond do
        stream.codecs ->
          Codecs.parse(stream.codecs)

        rendition = audio_rendition(stream, base, items) ->
          read_tracks_from_container([media, rendition])

        true ->
          read_tracks_from_container([media])
      end

    %{
      id: index,
      uri: url,
      bandwidth: stream.bandwidth,
      average_bandwidth: stream.average_bandwidth,
      resolution: resolution(stream.resolution),
      frame_rate: stream.frame_rate,
      name: stream.name,
      codecs: stream.codecs,
      tracks: tracks,
      container: media.container,
      playlist_type: media.playlist_type
    }
  end

  defp audio_rendition(%{audio: group}, base, items) do
    rendition =
      Enum.find(items, &match?(%Tags.Media{type: :audio, group_id: ^group, uri: "" <> _}, &1))

    rendition && media(resolve(base, rendition.uri))
  end

  defp read_tracks_from_container(medias) do
    tracks = Enum.map(medias, &media_tracks/1)

    if :unknown in tracks, do: :unknown, else: Enum.concat(tracks)
  end

  defp media_tracks(%{sample: nil}) do
    :unknown
  end

  defp media_tracks(%{container: container, sample: url}) do
    case fetch(url) do
      {:ok, binary} -> Codecs.from_media(container, binary)
      {:error, _reason} -> :unknown
    end
  end

  defp media(nil) do
    @no_media
  end

  defp media(url) do
    case fetch(url) do
      {:ok, playlist} -> media_of(playlist, url)
      {:error, _reason} -> @no_media
    end
  end

  defp media_of(playlist, url) do
    case ExM3U8.deserialize_media_playlist(playlist, []) do
      {:ok, %{timeline: timeline, info: info}} ->
        init = last(timeline, Tags.MediaInit)
        sample = init || last(timeline, Tags.Segment)

        %{
          container: if(init, do: :cmaf, else: :mpeg_ts),
          sample: sample && resolve(url, sample.uri),
          playlist_type: playlist_type(info)
        }

      {:error, _reason} ->
        @no_media
    end
  end

  defp playlist_type(%{end_list?: true}) do
    :vod
  end

  defp playlist_type(%{playlist_type: nil}) do
    :live
  end

  defp playlist_type(%{playlist_type: declared}) do
    declared
  end

  # The newest entry is the one a live playlist is least likely to have expired already.
  defp last(timeline, tag) do
    Enum.reduce(timeline, nil, fn item, last -> if is_struct(item, tag), do: item, else: last end)
  end

  defp resolution(nil) do
    nil
  end

  defp resolution({width, height}) do
    %{width: width, height: height}
  end

  defp resolve(_base, nil) do
    nil
  end

  defp resolve(base, uri) do
    base |> URI.merge(uri) |> URI.to_string()
  end

  defp fetch(url) do
    case Req.get(url, retry: false, receive_timeout: @receive_timeout) do
      {:ok, %Req.Response{status: 200, body: body}} when is_binary(body) -> {:ok, body}
      {:ok, %Req.Response{status: status}} -> {:error, "#{url}: HTTP #{status}"}
      {:error, error} -> {:error, "#{url}: #{Exception.message(error)}"}
    end
  end
end

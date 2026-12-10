defmodule StreamDoctor.Probe.Audio.DescriberTest do
  use ExUnit.Case, async: true

  import Membrane.ChildrenSpec
  import Membrane.Testing.Assertions

  alias Membrane.{Buffer, RawAudio, Testing, Time}
  alias StreamDoctor.Probe.Audio.Describer

  @format %RawAudio{sample_format: :s16le, channels: 1, sample_rate: 48_000}
  @symbol_samples 1440
  @buffer_samples 1024

  defp signal do
    :rand.seed(:exsss, {1, 2, 3})

    for sample <- 0..(48_000 - 1), into: <<>> do
      amplitude = if div(sample, 4800) |> rem(2) == 0, do: 12_000, else: 0
      <<round((:rand.uniform() - 0.5) * 2 * amplitude)::signed-little-16>>
    end
  end

  defp described(pcm, first_pts) do
    buffers =
      for {chunk, n} <- pcm |> chunks() |> Enum.with_index() do
        pts =
          if n == 0, do: first_pts, else: first_pts + n * @buffer_samples * Time.second() / 48_000

        %Buffer{payload: chunk, pts: round(pts)}
      end

    spec =
      child(:source, %Testing.Source{output: buffers, stream_format: @format})
      |> child(:describer, %Describer{notify: self()})

    pipeline = Testing.Pipeline.start_link_supervised!(spec: spec)
    assert_end_of_stream(pipeline, :describer)
    Testing.Pipeline.terminate(pipeline)
    collect()
  end

  defp chunks(<<>>), do: []

  defp chunks(pcm) do
    size = min(@buffer_samples * 2, byte_size(pcm))
    <<chunk::binary-size(size), rest::binary>> = pcm
    [chunk | chunks(rest)]
  end

  defp collect do
    receive do
      {:audio_symbol_described, index, descriptor} -> [{index, descriptor} | collect()]
    after
      200 -> []
    end
  end

  defp descriptors(symbols), do: Enum.map(symbols, &elem(&1, 1))

  test "symbols are numbered from zero" do
    indices = signal() |> described(0) |> Enum.map(&elem(&1, 0))
    assert indices == Enum.to_list(0..(length(indices) - 1))
  end

  test "a first pts of one symbol shifts the descriptors by one symbol" do
    pcm = signal()
    base = pcm |> described(0) |> descriptors()
    shifted = pcm |> described(div(@symbol_samples * Time.second(), 48_000)) |> descriptors()

    assert Enum.slice(shifted, 6..30) == Enum.slice(base, 5..29)
  end

  test "a negative first pts drops that many leading samples" do
    pcm = signal()
    dropped = binary_part(pcm, 2048, byte_size(pcm) - 2048)
    negative = pcm |> described(-div(1024 * Time.second(), 48_000)) |> descriptors()
    expected = dropped |> described(0) |> descriptors()

    assert negative == expected
  end
end

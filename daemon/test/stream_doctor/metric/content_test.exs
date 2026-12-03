defmodule StreamDoctor.Metric.ContentTest do
  use ExUnit.Case, async: true

  import Membrane.ChildrenSpec
  import Membrane.Testing.Assertions

  alias Membrane.{AAC, Buffer, RawAudio, Testing}
  alias StreamDoctor.{BufferTap, Collector, Metric}

  defp sine(ms, sample_rate) do
    for n <- 1..div(ms * sample_rate, 1000), into: <<>> do
      <<round(3000 * :math.sin(2 * :math.pi() * 440 * n / sample_rate))::signed-little-16>>
    end
  end

  defp listen(pcm, sample_rate, marker \\ []) do
    {:ok, collector} = Collector.start_link([{Metric.Content, []}])
    format = %RawAudio{sample_format: :s16le, channels: 1, sample_rate: sample_rate}

    buffers =
      for offset <- 0..(byte_size(pcm) - 1)//2048 do
        payload = binary_part(pcm, offset, min(2048, byte_size(pcm) - offset))
        %Buffer{payload: payload, pts: div(div(offset, 2) * Membrane.Time.second(), sample_rate)}
      end

    spec =
      [child(:source, %Testing.Source{output: buffers, stream_format: format})]
      |> Enum.concat(marker)
      |> Enum.reduce(&child(&2, &1))
      |> child(:encoder, AAC.FDK.Encoder)
      |> child(:parser, %AAC.Parser{out_encapsulation: :ADTS})
      |> child(:decoder, AAC.FDK.Decoder)
      |> child(:converter, %Membrane.FFmpeg.SWResample.Converter{
        output_stream_format: %{format | sample_rate: 48_000}
      })
      |> child(:tap, %BufferTap{
        on_buffer: fn %{payload: pcm, pts: pts}, _index ->
          Collector.record(collector, {:audio_samples_received, pcm, pts})
        end
      })
      |> child(:sink, Testing.Sink)

    pid = Testing.Pipeline.start_link_supervised!(spec: spec)
    assert_end_of_stream(pid, :sink, :input, 30_000)
    Testing.Pipeline.terminate(pid)

    Collector.report(collector).content
  end

  test "the marker tones are not silence" do
    silence = :binary.copy(<<0, 0>>, 2 * 48_000)

    assert %{status: :measured, audio: %{silence: %{total_ms: 0, max_ms: 0, events: []}}} =
             listen(silence, 48_000, [StreamDoctor.Probe.Audio.MarkerEncoder])
  end

  test "half a second without sound is silence, at any sample rate" do
    for sample_rate <- [48_000, 44_100, 32_000] do
      gap = :binary.copy(<<0, 0>>, div(sample_rate, 2))
      pcm = sine(2000, sample_rate) <> gap <> sine(2000, sample_rate)

      assert %{total_ms: ms, max_ms: ms, events: [%{start_ms: from, duration_ms: ms}]} =
               listen(pcm, sample_rate).audio.silence

      assert_in_delta ms, 500, 60
      assert_in_delta from, 2000, 80
    end
  end
end

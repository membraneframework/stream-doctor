defmodule StreamDoctor.Probe.Audio.FingerprintTest do
  use ExUnit.Case, async: true

  alias StreamDoctor.Probe.Audio.Fingerprint
  alias StreamDoctor.AudioSignal

  @rate 48_000
  @symbol_samples 1440
  @delay 336

  setup_all do
    signal = AudioSignal.generate(12)
    [signal: signal, descriptors: AudioSignal.describe(signal)]
  end

  test "describing yields consecutive indices and fixed-size descriptors", %{descriptors: d} do
    assert length(d) >= 390
    assert Enum.map(d, &elem(&1, 0)) == Enum.to_list(0..(length(d) - 1))
    assert d |> Enum.map(fn {_, bytes} -> byte_size(bytes) end) |> Enum.uniq() |> length() == 1
  end

  test "delayed, attenuated audio is numbered within 5 ms", ctx do
    delayed = <<noise(@delay, 40)::binary, attenuate(ctx.signal)::binary>>
    results = listen(ctx.descriptors, delayed)

    scored =
      for {symbol, position} <- results,
          position >= @rate,
          do: position - (symbol * @symbol_samples + @delay)

    assert length(scored) >= 350
    symbols = results |> Enum.map(&elem(&1, 0))
    assert symbols |> Enum.chunk_every(2, 1, :discard) |> Enum.all?(fn [a, b] -> b == a + 1 end)

    within = Enum.count(scored, &(abs(&1) <= 240))
    assert within / length(scored) >= 0.99
    median = scored |> Enum.sort() |> Enum.at(div(length(scored), 2))
    assert abs(median) <= 48
  end

  test "digital silence is not numbered", ctx do
    assert listen(ctx.descriptors, :binary.copy(<<0>>, @rate * 2 * 4)) == []
  end

  defp listen(descriptors, audio) do
    references = Fingerprint.references()

    Enum.each(descriptors, fn {index, bytes} ->
      Fingerprint.reference(references, index, bytes)
    end)

    listener = Fingerprint.listener(references)

    Enum.flat_map(AudioSignal.chunks(audio), &Fingerprint.listen(listener, &1)) ++
      Fingerprint.finish(listener)
  end

  defp attenuate(signal),
    do: for(<<s::16-signed-little <- signal>>, into: <<>>, do: <<div(s, 2)::16-signed-little>>)

  defp noise(count, amplitude) do
    for _ <- 1..count,
        into: <<>>,
        do: <<:rand.uniform(2 * amplitude + 1) - amplitude - 1::16-signed-little>>
  end
end

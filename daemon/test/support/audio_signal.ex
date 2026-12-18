defmodule StreamDoctor.AudioSignal do
  @moduledoc false

  alias StreamDoctor.Probe.Fingerprint.Audio

  @rate 48_000
  @chunk_bytes 2048
  @chunk_samples div(@chunk_bytes, 2)

  def generate(seconds) do
    :rand.seed(:exsss, {11, 22, 33})
    IO.iodata_to_binary(syllables(@rate * seconds, []))
  end

  def describe(signal) do
    describer = Audio.describer()

    Enum.flat_map(chunks(signal), &Audio.describe(describer, &1, 0))
  end

  def references(descriptors) do
    references = Audio.references()

    for {index, descriptor} <- descriptors do
      :ok = Audio.add_reference(references, index, descriptor)
    end

    references
  end

  def observed(signal, offset \\ 0) do
    for {chunk, index} <- Enum.with_index(chunks(signal)) do
      {chunk, offset + div(index * @chunk_samples * Membrane.Time.second(), @rate)}
    end
  end

  def chunks(<<chunk::binary-size(@chunk_bytes), rest::binary>>), do: [chunk | chunks(rest)]
  def chunks(<<>>), do: []
  def chunks(rest), do: [rest]

  defp syllables(remaining, acc) when remaining <= 0, do: Enum.reverse(acc)

  defp syllables(remaining, acc) do
    length = min(remaining, round(@rate * (0.06 + :rand.uniform() * 0.19)))
    pause = if :rand.uniform() < 0.15, do: min(remaining - length, round(@rate * 0.03)), else: 0
    syllables(remaining - length - pause, [<<burst(length)::binary, 0::size(pause * 16)>> | acc])
  end

  defp burst(length) do
    amplitude = 2000 + :rand.uniform(8000)

    tones =
      for _ <- 1..(1 + :rand.uniform(2)),
          do: 2 * :math.pi() * (300 + :rand.uniform() * 3200) / @rate

    scale = amplitude / length(tones)

    for i <- 0..(length - 1), into: <<>> do
      tone = tones |> Enum.map(&:math.sin(&1 * i)) |> Enum.sum()
      value = scale * tone + (:rand.uniform() - 0.5) * amplitude * 0.2
      <<round(value)::16-signed-little>>
    end
  end
end

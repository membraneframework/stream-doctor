defmodule StreamDoctor.Probe.Fingerprint.AudioTest do
  use ExUnit.Case, async: true

  alias StreamDoctor.AudioSignal
  alias StreamDoctor.Probe.Audio.Tone
  alias StreamDoctor.Probe.Fingerprint.Audio

  @jump Membrane.Time.seconds(2)

  test "symbols get the pts of the buffer holding them across a jump in pts" do
    signal = AudioSignal.generate(8)
    references = AudioSignal.references(AudioSignal.describe(signal))

    half = 4 * 48_000 * 2
    <<first::binary-size(^half), second::binary>> = signal

    matcher = Audio.matcher(references)
    early = Audio.observe(matcher, first, 0)
    late = Audio.observe(matcher, second, 4 * Membrane.Time.second() + @jump)
    found = early ++ late ++ Audio.finish(matcher)

    errors =
      for {symbol, pts} <- found, symbol * Tone.symbol_ms() >= 1000 do
        jump = if symbol * Tone.symbol_ms() >= 4000, do: @jump, else: 0
        pts - (Membrane.Time.milliseconds(symbol * Tone.symbol_ms()) + jump)
      end

    assert length(errors) > 200
    assert Enum.all?(errors, &(abs(&1) <= Membrane.Time.milliseconds(25)))
  end

  test "symbols follow the sample count when each buffer carries the previous buffer's pts" do
    signal = AudioSignal.generate(8)
    references = AudioSignal.references(AudioSignal.describe(signal))

    samples = 1114
    chunks = for <<chunk::binary-size(^samples * 2) <- signal>>, do: chunk

    matcher = Audio.matcher(references)

    found =
      chunks
      |> Enum.with_index()
      |> Enum.flat_map(fn {chunk, i} ->
        Audio.observe(
          matcher,
          chunk,
          div(max(i - 1, 0) * samples * Membrane.Time.second(), 48_000)
        )
      end)

    errors =
      for {symbol, pts} <- found ++ Audio.finish(matcher),
          symbol * Tone.symbol_ms() >= 1000,
          do: pts - Membrane.Time.milliseconds(symbol * Tone.symbol_ms())

    assert length(errors) > 200

    assert abs(Enum.at(Enum.sort(errors), div(length(errors), 2))) <=
             Membrane.Time.milliseconds(5)
  end

  test "nothing is numbered when no buffer carries a pts" do
    signal = AudioSignal.generate(3)
    references = AudioSignal.references(AudioSignal.describe(signal))

    matcher = Audio.matcher(references)
    found = Audio.observe(matcher, signal, nil)
    assert Enum.all?(found ++ Audio.finish(matcher), &match?({_symbol, nil}, &1))
  end

  test "pcm with an odd byte count is refused with the reason" do
    assert_raise RuntimeError, ~r/even byte count, got 3/, fn ->
      Audio.describe(Audio.describer(), <<0, 0, 0>>, nil)
    end

    assert_raise RuntimeError, ~r/even byte count, got 3/, fn ->
      Audio.observe(Audio.matcher(Audio.references()), <<0, 0, 0>>, nil)
    end
  end

  test "a descriptor of the wrong length is refused with the reason" do
    assert_raise RuntimeError, ~r/descriptor of \d+ bytes, got 10 bytes/, fn ->
      Audio.add_reference(Audio.references(), 0, <<0::80>>)
    end
  end
end

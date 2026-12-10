defmodule StreamDoctor.Probe.Audio.ListenerTest do
  use ExUnit.Case, async: true

  alias StreamDoctor.AudioSignal
  alias StreamDoctor.Probe.Audio.Fingerprint
  alias StreamDoctor.Probe.Audio.Listener

  @jump Membrane.Time.seconds(2)

  test "symbols get the pts of the buffer holding them across a jump in pts" do
    signal = AudioSignal.generate(8)
    references = Fingerprint.references()

    for {index, descriptor} <- AudioSignal.describe(signal) do
      :ok = Fingerprint.reference(references, index, descriptor)
    end

    half = 4 * 48_000 * 2
    <<first::binary-size(half), second::binary>> = signal

    {early, listener} = Listener.observe(Listener.new(references), first, 0)
    {late, listener} = Listener.observe(listener, second, 4 * Membrane.Time.second() + @jump)
    found = early ++ late ++ Listener.finish(listener)

    errors =
      for {symbol, pts} <- found, symbol * 30 >= 1000 do
        jump = if symbol * 30 >= 4000, do: @jump, else: 0
        pts - (Membrane.Time.milliseconds(symbol * 30) + jump)
      end

    assert length(errors) > 200
    assert Enum.all?(errors, &(abs(&1) <= Membrane.Time.milliseconds(25)))
  end

  test "symbols follow the sample count when each buffer carries the previous buffer's pts" do
    signal = AudioSignal.generate(8)
    references = Fingerprint.references()

    for {index, descriptor} <- AudioSignal.describe(signal) do
      :ok = Fingerprint.reference(references, index, descriptor)
    end

    samples = 1114
    chunks = for <<chunk::binary-size(samples * 2) <- signal>>, do: chunk

    {found, listener} =
      chunks
      |> Enum.with_index()
      |> Enum.flat_map_reduce(Listener.new(references), fn {chunk, i}, listener ->
        Listener.observe(
          listener,
          chunk,
          div(max(i - 1, 0) * samples * Membrane.Time.second(), 48_000)
        )
      end)

    errors =
      for {symbol, pts} <- found ++ Listener.finish(listener),
          symbol * 30 >= 1000,
          do: pts - Membrane.Time.milliseconds(symbol * 30)

    assert length(errors) > 200

    assert abs(Enum.at(Enum.sort(errors), div(length(errors), 2))) <=
             Membrane.Time.milliseconds(5)
  end

  test "nothing is numbered when no buffer carries a pts" do
    signal = AudioSignal.generate(3)
    references = Fingerprint.references()

    for {index, descriptor} <- AudioSignal.describe(signal) do
      :ok = Fingerprint.reference(references, index, descriptor)
    end

    {found, listener} = Listener.observe(Listener.new(references), signal, nil)
    assert Enum.all?(found ++ Listener.finish(listener), &match?({_symbol, nil}, &1))
  end
end

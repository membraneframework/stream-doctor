defmodule StreamDoctor.Probe.ToneTest do
  use ExUnit.Case, async: true

  alias StreamDoctor.Probe.Audio.Tone

  @sample_rate 44_100

  setup do
    [tone: Tone.new(@sample_rate)]
  end

  test "symbol round-trip", %{tone: tone} do
    for symbol_number <- [0, 1, 42, 1023, 1100] do
      window = Tone.symbol_samples(tone, symbol_number)

      assert {:ok, rem(symbol_number, Tone.max_symbol())} ==
               Tone.decode(tone, window)
    end
  end

  test "find_alignment recovers the symbol boundary", %{tone: tone} do
    symbol_bytes = Tone.symbol_bytes(tone)
    offset = div(symbol_bytes, 3)
    silence = :binary.copy(<<0>>, offset)

    symbols =
      Enum.map(
        100..(100 + Tone.alignment_buffer_symbols()),
        &Tone.symbol_samples(tone, &1)
      )

    buffer = IO.iodata_to_binary([silence | symbols])

    assert {:ok, found} = Tone.find_alignment(tone, buffer)
    assert abs(found - offset) <= div(symbol_bytes, 16)

    assert {:error, :markers_not_found} ==
             Tone.find_alignment(
               tone,
               :binary.copy(<<0>>, byte_size(buffer))
             )
  end

  test "silence reports missing marker", %{tone: tone} do
    silence = :binary.copy(<<0>>, Tone.symbol_bytes(tone))
    assert {:error, :markers_not_found} == Tone.decode(tone, silence)
  end

  test "decode survives spectral tilt attenuating high frequencies", %{tone: tone} do
    # Symbol 42 has the digits 0, 0, 2, 2, 2 and the check digits 0, 3, 1, so one
    # tone per group; plus the 500 Hz reference. Amplitudes fall with frequency
    # (-10 dB power at 5 kHz), as after lowpass filtering.
    n = div(Tone.symbol_bytes(tone), 2)

    window =
      for i <- 0..(n - 1), into: <<>> do
        value =
          [500, 1600, 2200, 3100, 3700, 4300, 4600, 5650, 5950]
          |> Enum.map(fn freq ->
            amplitude = 3000 * :math.sqrt(500 / freq)
            amplitude * :math.sin(2 * :math.pi() * freq * i / @sample_rate)
          end)
          |> Enum.sum()

        <<round(value)::16-signed-little>>
      end

    assert {:ok, 42} == Tone.decode(tone, window)
  end

  test "decode survives small misalignment and noise", %{tone: tone} do
    symbol_bytes = Tone.symbol_bytes(tone)
    shift = div(symbol_bytes, 32)

    stream =
      [41, 42, 43]
      |> Enum.map(&Tone.symbol_samples(tone, &1))
      |> IO.iodata_to_binary()

    noisy_window =
      stream
      |> binary_part(symbol_bytes + shift, symbol_bytes)
      |> then(fn window ->
        for <<sample::16-signed-little <- window>>, into: <<>> do
          <<round(sample + 200.0 * :math.sin(sample))::16-signed-little>>
        end
      end)

    assert {:ok, 42} == Tone.decode(tone, noisy_window)
  end

  test "offset_samples tells where the symbol starts", %{tone: tone} do
    symbol_bytes = Tone.symbol_bytes(tone)

    stream =
      [41, 42, 43]
      |> Enum.map(&Tone.symbol_samples(tone, &1))
      |> IO.iodata_to_binary()

    late_window = binary_part(stream, symbol_bytes + 200, symbol_bytes)

    assert_in_delta Tone.offset_samples(tone, late_window, 42), -100, 1
    assert Tone.offset_samples(tone, late_window, 45) == :unknown
  end
end

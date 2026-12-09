defmodule StreamDoctor.Streamer.Input.Synthetic.VideoSource do
  @moduledoc """
  Generates I420 frames: the Membrane jellyfish bouncing off the edges over scrolling colour bars, with a clock showing the stream time.
  """

  use Membrane.Source

  alias Membrane.{Buffer, RawVideo}

  def_options width: [spec: pos_integer()],
              height: [spec: pos_integer()],
              framerate: [spec: {pos_integer(), pos_integer()}],
              duration: [spec: Membrane.Time.t() | :infinity, default: :infinity]

  def_output_pad :output,
    accepted_format: %RawVideo{pixel_format: :I420},
    flow_control: :manual

  @bars [
    {210, 16, 146},
    {170, 166, 16},
    {145, 54, 34},
    {106, 202, 222},
    {81, 90, 240},
    {41, 240, 110}
  ]
  @scroll 4
  @pulse Membrane.Time.milliseconds(1500)

  @logo_path Path.join(__DIR__, "membrane_logo.raw.gz")
  @external_resource @logo_path
  @logo_size 256
  # The file holds one byte per pixel saying how much of it the jellyfish covers.
  @logo @logo_path |> File.read!() |> :zlib.gunzip()
  @directions 64
  @black %{y: 16, u: 128, v: 128}
  @white %{y: 235, u: 128, v: 128}

  @clock_rows 7
  @font %{
    ?0 => ~w(000 111 101 101 101 111 000)c,
    ?1 => ~w(000 010 110 010 010 111 000)c,
    ?2 => ~w(000 111 001 111 100 111 000)c,
    ?3 => ~w(000 111 001 111 001 111 000)c,
    ?4 => ~w(000 101 101 111 001 001 000)c,
    ?5 => ~w(000 111 100 111 001 111 000)c,
    ?6 => ~w(000 111 100 111 101 111 000)c,
    ?7 => ~w(000 111 001 001 001 001 000)c,
    ?8 => ~w(000 111 101 111 101 111 000)c,
    ?9 => ~w(000 111 101 111 001 111 000)c,
    ?: => ~w(000 000 010 000 010 000 000)c,
    ?. => ~w(000 000 000 000 000 010 000)c
  }

  @impl true
  def handle_init(_ctx, opts) do
    {num, den} = opts.framerate
    side = even(max(2, min(div(opts.width, 4), div(opts.height, 4))))

    state = %{
      format: %RawVideo{
        width: opts.width,
        height: opts.height,
        pixel_format: :I420,
        framerate: opts.framerate,
        aligned: true
      },
      frame: 0,
      frame_duration: div(Membrane.Time.second() * den, num),
      frames: frames(opts.duration, num, den),
      rows: rows(opts.width),
      side: side,
      clock_scale: 2 * div(min(opts.width, opts.height), 160),
      sprites: %{}
    }

    {[], state}
  end

  @impl true
  def handle_playing(_ctx, state) do
    {[stream_format: {:output, state.format}], state}
  end

  @impl true
  def handle_demand(:output, _size, :buffers, _ctx, state) do
    if over?(state) do
      {[end_of_stream: :output], state}
    else
      {payload, state} = frame(state)
      buffer = %Buffer{payload: payload, pts: state.frame * state.frame_duration}

      {[buffer: {:output, buffer}, redemand: :output], %{state | frame: state.frame + 1}}
    end
  end

  defp frames(:infinity, _num, _den), do: :infinity
  defp frames(duration, num, den), do: div(duration * num, den * Membrane.Time.second())

  defp over?(%{frames: :infinity}), do: false
  defp over?(%{frames: frames, frame: frame}), do: frame >= frames

  defp rows(width) do
    count = length(@bars)

    build = fn size, component ->
      for x <- 0..(size - 1), into: <<>> do
        <<@bars |> Enum.at(div(x * count, size)) |> elem(component)>>
      end
    end

    %{
      y: build.(width, 0),
      u: build.(div(width, 2), 1),
      v: build.(div(width, 2), 2)
    }
  end

  defp frame(state) do
    offset = rem(state.frame * @scroll, byte_size(state.rows.y))
    {along, across} = path(state, state.frame)
    {next_along, next_across} = path(state, state.frame + 1)
    {x, dx} = bounce(round(along + across), state.format.width - state.side)
    clock_height = @clock_rows * state.clock_scale
    {top, dy} = bounce(round(along - across), state.format.height - state.side - clock_height)
    forward = next_along - along
    sideways = next_across - across
    angle = :math.atan2(dy * (forward - sideways), dx * (forward + sideways))
    index = Integer.mod(round(angle * @directions / (2 * :math.pi())), @directions)
    state = update_in(state, [:sprites, index], &(&1 || sprite(state.side, index)))
    sprite = state.sprites[index]

    payload =
      plane(state, :y, sprite.y, offset, x, top) <>
        plane(state, :u, sprite.u, div(offset, 2), div(x, 2), div(top, 2)) <>
        plane(state, :v, sprite.v, div(offset, 2), div(x, 2), div(top, 2))

    {payload, state}
  end

  defp path(state, frame) do
    pulses = frame * state.frame_duration / @pulse
    phase = pulses - trunc(pulses)
    along = state.side * (2 * pulses + phase * (1 - phase))
    {along, state.side / 2 * :math.sin(:math.pi() * pulses)}
  end

  defp plane(state, component, sprite, offset, x, top) do
    background = rotate(state.rows[component], offset)
    shrink = if(component == :y, do: 1, else: 2)
    scale = div(state.clock_scale, shrink)

    jellyfish =
      for spans <- sprite, into: <<>> do
        Enum.reduce(spans, background, fn {start, length}, row ->
          splice(row, x + start, length, @black[component])
        end)
      end

    below = div(state.format.height, shrink) - @clock_rows * scale - top - length(sprite)

    clock(state, component, background, scale) <>
      :binary.copy(background, top) <>
      jellyfish <>
      :binary.copy(background, below)
  end

  defp clock(state, component, background, scale) do
    milliseconds = Membrane.Time.as_milliseconds(state.frame * state.frame_duration, :round)
    time = Time.add(~T[00:00:00.000], milliseconds, :millisecond)
    text = to_charlist(Time.to_string(time))
    box = splice(background, 0, (4 * length(text) + 1) * scale, @white[component])

    for line <- 0..(@clock_rows - 1), into: <<>> do
      row =
        for {char, index} <- Enum.with_index(text),
            {?1, column} <- Enum.with_index(Enum.at(@font[char], line)),
            reduce: box do
          row -> splice(row, (4 * index + column + 1) * scale, scale, @black[component])
        end

      :binary.copy(row, scale)
    end
  end

  defp bounce(_distance, 0) do
    {0, 1}
  end

  defp bounce(distance, span) do
    position = rem(distance, 2 * span)
    if position < span, do: {even(position), 1}, else: {even(2 * span - position), -1}
  end

  defp sprite(side, index) do
    angle = 2 * :math.pi() * index / @directions
    chroma = spans(div(side, 2), angle)
    %{y: spans(side, angle), u: chroma, v: chroma}
  end

  defp spans(size, angle) do
    {sin, cos, half} = {:math.sin(angle), :math.cos(angle), @logo_size / 2}

    for row <- 0..(size - 1) do
      inside? = fn column ->
        dx = (column + 0.5) * @logo_size / size - half
        dy = (row + 0.5) * @logo_size / size - half
        logo?(floor(half + dx * cos + dy * sin), floor(half - dx * sin + dy * cos))
      end

      for [first | _] = run <- Enum.chunk_by(0..(size - 1), inside?), inside?.(first) do
        {first, length(run)}
      end
    end
  end

  defp logo?(x, y) do
    x in 0..(@logo_size - 1) and y in 0..(@logo_size - 1) and
      :binary.at(@logo, @logo_size * y + x) >= 128
  end

  defp rotate(row, 0), do: row

  defp rotate(row, offset) do
    size = byte_size(row)
    binary_part(row, offset, size - offset) <> binary_part(row, 0, offset)
  end

  defp splice(row, x, length, value) do
    size = byte_size(row)

    binary_part(row, 0, x) <>
      :binary.copy(<<value>>, length) <>
      binary_part(row, x + length, size - x - length)
  end

  defp even(n), do: n - rem(n, 2)
end

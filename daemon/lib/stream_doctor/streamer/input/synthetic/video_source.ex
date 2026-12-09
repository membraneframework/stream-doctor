defmodule StreamDoctor.Streamer.Input.Synthetic.VideoSource do
  @moduledoc """
  Generates I420 frames: the Membrane jellyfish swimming in pulses along curved lines over scrolling colour bars, turning around whenever it bounces off a frame edge.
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

  @logo_path Path.join(__DIR__, "membrane_logo.raw.gz")
  @external_resource @logo_path
  @logo_size 256
  # The file holds one 256x256 plane saying how much of each pixel the jellyfish covers.
  @logo @logo_path |> File.read!() |> :zlib.gunzip()
  # The jellyfish in the logo points 60 degrees up from the right, and screen angles grow downwards.
  @logo_heading -:math.pi() / 3
  @headings 64
  @black %{y: 16, u: 128, v: 128}

  @pulse_seconds 1.5
  @drag 1.2
  @veer :math.pi() / 3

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
      sprites: %{},
      pulse: max(1, round(@pulse_seconds * num / den)),
      x: (opts.width - side) / 2,
      y: (opts.height - side) / 2,
      heading: 0.5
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
    state = swim(state)
    turn = (state.heading - @logo_heading) * @headings / (2 * :math.pi())
    index = Integer.mod(round(turn), @headings)
    state = update_in(state, [:sprites, index], &(&1 || sprite(state.side, index)))
    offset = rem(state.frame * @scroll, state.format.width)
    x = even(round(state.x))
    top = even(round(state.y))

    payload =
      plane(state, :y, index, offset, x, top) <>
        plane(state, :u, index, div(offset, 2), div(x, 2), div(top, 2)) <>
        plane(state, :v, index, div(offset, 2), div(x, 2), div(top, 2))

    {payload, state}
  end

  defp plane(state, component, index, offset, x, top) do
    background = rotate(state.rows[component], offset)
    sprite = state.sprites[index][component]
    height = div(state.format.height, if(component == :y, do: 1, else: 2))

    jellyfish =
      for spans <- sprite, into: <<>> do
        Enum.reduce(spans, background, fn {start, length}, row ->
          splice(row, x + start, length, @black[component])
        end)
      end

    :binary.copy(background, top) <>
      jellyfish <>
      :binary.copy(background, height - top - length(sprite))
  end

  # Each pulse is a kick that drag slows down exponentially, and every other pulse veers the other way.
  defp swim(state) do
    phase = rem(state.frame, state.pulse) / state.pulse
    kick = @drag * :math.exp(-@drag * phase) / (1 - :math.exp(-@drag)) / state.pulse
    veer = if rem(div(state.frame, state.pulse), 2) == 0, do: @veer, else: -@veer
    heading = state.heading + veer * kick
    step = 2 * state.side * kick

    {x, bounced_x?} =
      reflect(state.x + step * :math.cos(heading), state.format.width - state.side)

    {y, bounced_y?} =
      reflect(state.y + step * :math.sin(heading), state.format.height - state.side)

    heading = if bounced_x?, do: :math.pi() - heading, else: heading
    heading = if bounced_y?, do: -heading, else: heading

    %{state | x: x, y: y, heading: heading}
  end

  defp reflect(position, span) when position < 0, do: {min(-position, span), true}
  defp reflect(position, span) when position > span, do: {max(2 * span - position, 0), true}
  defp reflect(position, _span), do: {position, false}

  defp sprite(side, index) do
    angle = 2 * :math.pi() * index / @headings
    chroma = spans(div(side, 2), angle)
    %{y: spans(side, angle), u: chroma, v: chroma}
  end

  defp spans(size, angle) do
    {sin, cos, half} = {:math.sin(angle), :math.cos(angle), @logo_size / 2}

    for row <- 0..(size - 1) do
      inside? = fn column ->
        dx = (column + 0.5) * @logo_size / size - half
        dy = (row + 0.5) * @logo_size / size - half
        covered?(half + dx * cos + dy * sin, half - dx * sin + dy * cos)
      end

      0..(size - 1)
      |> Enum.chunk_by(inside?)
      |> Enum.filter(&inside?.(hd(&1)))
      |> Enum.map(&{hd(&1), length(&1)})
    end
  end

  defp covered?(x, y) do
    {left, top} = {floor(x - 0.5), floor(y - 0.5)}
    upper = mix(coverage(left, top), coverage(left + 1, top), x - 0.5 - left)
    lower = mix(coverage(left, top + 1), coverage(left + 1, top + 1), x - 0.5 - left)
    mix(upper, lower, y - 0.5 - top) >= 128
  end

  defp coverage(x, y) when x in 0..(@logo_size - 1)//1 and y in 0..(@logo_size - 1)//1 do
    :binary.at(@logo, @logo_size * y + x)
  end

  defp coverage(_x, _y), do: 0

  defp mix(from, to, share), do: from + (to - from) * share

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

defmodule StreamDoctor.Probe.Video.BlackDetector do
  @moduledoc """
  Reports whether each frame's picture is black to a collector. Frames pass through unchanged.
  """

  use Membrane.Filter

  alias Membrane.RawVideo

  def_input_pad :input, accepted_format: %RawVideo{pixel_format: :I420}
  def_output_pad :output, accepted_format: %RawVideo{pixel_format: :I420}

  def_options collector: [
                spec: pid(),
                description: "Gets `{:video_picture_received, black?, pts}`."
              ]

  @impl true
  def handle_buffer(:input, buffer, ctx, state) do
    %RawVideo{width: width, height: height} = ctx.pads.input.stream_format
    black? = StreamDoctor.Native.video_black?(buffer.payload, width, height)
    StreamDoctor.Collector.record(state.collector, {:video_picture_received, black?, buffer.pts})

    {[buffer: {:output, buffer}], state}
  end
end

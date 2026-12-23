defmodule StreamDoctor.Streamer.DropPriming do
  @moduledoc """
  Drops buffers timestamped before zero: an encoder's priming output, which an MP4 muxer would
  otherwise start at zero.
  """

  use Membrane.Filter

  def_input_pad :input, accepted_format: _any
  def_output_pad :output, accepted_format: _any

  @impl true
  def handle_buffer(:input, %{pts: pts}, _ctx, state) when pts < 0, do: {[], state}

  @impl true
  def handle_buffer(:input, buffer, _ctx, state), do: {[buffer: {:output, buffer}], state}
end

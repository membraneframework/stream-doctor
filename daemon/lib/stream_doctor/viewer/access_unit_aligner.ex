defmodule StreamDoctor.Viewer.AccessUnitAligner do
  @moduledoc """
  Declares a raw H.264 stream, one access unit per buffer, as access-unit aligned. Otherwise the
  parser stamps a frame with the timestamps of the next buffer.
  """

  use Membrane.Filter

  alias Membrane.{H264, RemoteStream}

  def_input_pad :input, accepted_format: %RemoteStream{content_format: H264}
  def_output_pad :output, accepted_format: %H264{alignment: :au}

  @impl true
  def handle_stream_format(:input, _format, _ctx, state) do
    format = %H264{alignment: :au, stream_structure: :annexb}
    {[stream_format: {:output, format}], state}
  end

  @impl true
  def handle_buffer(:input, buffer, _ctx, state) do
    {[buffer: {:output, buffer}], state}
  end
end

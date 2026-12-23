defmodule StreamDoctor.Streamer.DropPrimingTest do
  use ExUnit.Case, async: true

  alias Membrane.Buffer
  alias StreamDoctor.Streamer.DropPriming

  test "drops buffers timestamped before zero and passes the rest" do
    priming = %Buffer{payload: <<>>, pts: -1}
    first = %Buffer{payload: <<>>, pts: 0}

    assert {[], :state} = DropPriming.handle_buffer(:input, priming, %{}, :state)

    assert {[buffer: {:output, ^first}], :state} =
             DropPriming.handle_buffer(:input, first, %{}, :state)
  end
end

defmodule StreamDoctor.Streamer.Input.FileTest do
  use ExUnit.Case, async: true

  alias Membrane.{AAC, H264, H265}
  alias StreamDoctor.Streamer.Input.File

  test "an audio and a video track each become a builder of their kind" do
    assert %{video: _video, audio: _audio} = File.tracks([{1, %H264{}}, {2, %AAC{}}])
  end

  test "a second track of the same kind is refused instead of silently dropped" do
    assert_raise RuntimeError, ~r/one audio track/, fn ->
      File.tracks([{1, %H264{}}, {2, %AAC{}}, {3, %AAC{}}])
    end
  end

  test "H.265 is refused when passed through, with the way out" do
    assert_raise RuntimeError, ~r/H\.265 cannot be sent unchanged.*method: markers/, fn ->
      File.passthrough([{1, %H265{}}], self())
    end
  end

  test "passthrough describes each track the file has" do
    assert {%{video: _video, audio: _audio}, [_describe_video, _describe_audio]} =
             File.passthrough([{1, %H264{}}, {2, %AAC{}}], self())

    assert {%{audio: _audio}, [_describe_audio]} = File.passthrough([{1, %AAC{}}], self())
  end
end

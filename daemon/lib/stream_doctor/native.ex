defmodule StreamDoctor.Native do
  @moduledoc false

  use Rustler, otp_app: :stream_doctor, crate: :stream_doctor_native_nif

  def bar_max_frame, do: :erlang.nif_error(:nif_not_loaded)
  def bar_new(_width, _height), do: :erlang.nif_error(:nif_not_loaded)
  def bar_encode(_bar, _payload, _frame_number), do: :erlang.nif_error(:nif_not_loaded)
  def bar_decode(_bar, _payload), do: :erlang.nif_error(:nif_not_loaded)

  def tone_new(_sample_rate), do: :erlang.nif_error(:nif_not_loaded)
  def tone_max_symbol, do: :erlang.nif_error(:nif_not_loaded)
  def tone_symbol_ms, do: :erlang.nif_error(:nif_not_loaded)
  def tone_scan_symbols, do: :erlang.nif_error(:nif_not_loaded)
  def tone_symbol_bytes(_tone), do: :erlang.nif_error(:nif_not_loaded)
  def tone_encode(_tone, _payload, _symbol_number), do: :erlang.nif_error(:nif_not_loaded)
  def tone_find_alignment(_tone, _payload), do: :erlang.nif_error(:nif_not_loaded)
  def tone_decode(_tone, _payload), do: :erlang.nif_error(:nif_not_loaded)

  def video_black?(_frame, _width, _height), do: :erlang.nif_error(:nif_not_loaded)

  def wide_thumbnail(_frame, _width, _height), do: :erlang.nif_error(:nif_not_loaded)
  def references_new, do: :erlang.nif_error(:nif_not_loaded)
  def references_insert(_references, _index, _wide), do: :erlang.nif_error(:nif_not_loaded)
  def matcher_new(_references), do: :erlang.nif_error(:nif_not_loaded)
  def matcher_observe(_matcher, _wide, _tag), do: :erlang.nif_error(:nif_not_loaded)
  def matcher_finish(_matcher), do: :erlang.nif_error(:nif_not_loaded)

  def audio_references_new, do: :erlang.nif_error(:nif_not_loaded)
  def audio_describer_new, do: :erlang.nif_error(:nif_not_loaded)
  def audio_describer_push(_describer, _pcm), do: :erlang.nif_error(:nif_not_loaded)
  def audio_describer_finish(_describer), do: :erlang.nif_error(:nif_not_loaded)
  def audio_listener_new(_references), do: :erlang.nif_error(:nif_not_loaded)
  def audio_listener_push(_listener, _pcm), do: :erlang.nif_error(:nif_not_loaded)
  def audio_listener_finish(_listener), do: :erlang.nif_error(:nif_not_loaded)
end

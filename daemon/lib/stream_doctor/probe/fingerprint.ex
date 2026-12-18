defmodule StreamDoctor.Probe.Fingerprint do
  @moduledoc false

  alias StreamDoctor.Probe.Fingerprint.Audio
  alias StreamDoctor.Probe.Fingerprint.Video

  @type track :: :video | :audio
  @type references :: %{video: Video.references(), audio: Audio.references()}
  @type matcher :: %{video: Video.matcher(), audio: Audio.matcher()}

  @tracks %{video: Video, audio: Audio}

  @spec references() :: references()
  def references, do: Map.new(@tracks, fn {track, module} -> {track, module.references()} end)

  @spec add_reference(references(), track(), non_neg_integer(), binary()) :: :ok
  def add_reference(references, track, index, descriptor) do
    @tracks[track].add_reference(references[track], index, descriptor)
  end

  @spec matcher(references()) :: matcher()
  def matcher(references) do
    Map.new(@tracks, fn {track, module} -> {track, module.matcher(references[track])} end)
  end

  @spec observe(matcher(), track(), binary(), Membrane.Time.t() | nil) ::
          [{non_neg_integer(), Membrane.Time.t() | nil}]
  def observe(matcher, track, payload, pts),
    do: @tracks[track].observe(matcher[track], payload, pts)

  @spec finish(matcher(), track()) :: [{non_neg_integer(), Membrane.Time.t() | nil}]
  def finish(matcher, track), do: @tracks[track].finish(matcher[track])
end

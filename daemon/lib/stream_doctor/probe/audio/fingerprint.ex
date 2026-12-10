defmodule StreamDoctor.Probe.Audio.Fingerprint do
  @moduledoc false

  alias StreamDoctor.Native

  @opaque references :: reference()
  @opaque describer :: reference()
  @opaque listener :: reference()

  @spec references() :: references()
  defdelegate references(), to: Native, as: :audio_references_new

  @spec reference(references(), non_neg_integer(), binary()) :: :ok
  defdelegate reference(references, index, descriptor), to: Native, as: :references_insert

  @spec describer() :: describer()
  defdelegate describer(), to: Native, as: :audio_describer_new

  @spec describe(describer(), binary()) :: [{non_neg_integer(), binary()}]
  defdelegate describe(describer, pcm), to: Native, as: :audio_describer_push

  @spec flush(describer()) :: [{non_neg_integer(), binary()}]
  defdelegate flush(describer), to: Native, as: :audio_describer_finish

  @spec listener(references()) :: listener()
  defdelegate listener(references), to: Native, as: :audio_listener_new

  @spec listen(listener(), binary()) :: [{non_neg_integer(), float()}]
  defdelegate listen(listener, pcm), to: Native, as: :audio_listener_push

  @spec finish(listener()) :: [{non_neg_integer(), float()}]
  defdelegate finish(listener), to: Native, as: :audio_listener_finish
end

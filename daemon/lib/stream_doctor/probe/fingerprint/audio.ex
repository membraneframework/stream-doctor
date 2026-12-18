defmodule StreamDoctor.Probe.Fingerprint.Audio do
  @moduledoc false

  alias StreamDoctor.Native

  @opaque references :: reference()
  @opaque describer :: reference()
  @opaque matcher :: reference()

  @spec references() :: references()
  defdelegate references(), to: Native, as: :audio_references_new

  @spec add_reference(references(), non_neg_integer(), binary()) :: :ok
  def add_reference(references, index, descriptor) do
    references |> Native.references_insert(index, descriptor) |> ok!()
  end

  @spec describer() :: describer()
  defdelegate describer(), to: Native, as: :audio_describer_new

  @spec describe(describer(), binary(), Membrane.Time.t() | nil) ::
          [{non_neg_integer(), binary()}]
  def describe(describer, pcm, pts) do
    describer |> Native.audio_describer_push(pcm, pts) |> ok!()
  end

  @spec matcher(references()) :: matcher()
  defdelegate matcher(references), to: Native, as: :audio_matcher_new

  @spec observe(matcher(), binary(), Membrane.Time.t() | nil) ::
          [{non_neg_integer(), Membrane.Time.t() | nil}]
  def observe(matcher, pcm, pts) do
    matcher |> Native.audio_matcher_observe(pcm, pts) |> ok!()
  end

  @spec finish(matcher()) :: [{non_neg_integer(), Membrane.Time.t() | nil}]
  defdelegate finish(matcher), to: Native, as: :audio_matcher_finish

  defp ok!({:ok, value}), do: value
  defp ok!({:error, message}), do: raise(message)
end

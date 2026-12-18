defmodule StreamDoctor.Probe.Fingerprint.Video do
  @moduledoc false

  alias StreamDoctor.Native

  @opaque matcher :: reference()
  @opaque references :: reference()

  @spec references() :: references()
  defdelegate references(), to: Native, as: :video_references_new

  @spec matcher(references()) :: matcher()
  defdelegate matcher(references), to: Native, as: :video_matcher_new

  @spec describe(binary(), pos_integer(), pos_integer()) :: binary()
  defdelegate describe(frame, width, height), to: Native, as: :thumbnail

  @spec add_reference(references(), non_neg_integer(), binary()) :: :ok
  def add_reference(references, index, thumbnail) do
    references |> Native.references_insert(index, thumbnail) |> ok!()
  end

  @spec observe(matcher(), binary(), Membrane.Time.t()) ::
          [{non_neg_integer(), Membrane.Time.t()}]
  def observe(matcher, thumbnail, pts) do
    matcher |> Native.video_matcher_observe(thumbnail, pts) |> ok!()
  end

  @spec finish(matcher()) :: [{non_neg_integer(), Membrane.Time.t()}]
  defdelegate finish(matcher), to: Native, as: :video_matcher_finish

  defp ok!({:ok, value}), do: value
  defp ok!({:error, message}), do: raise(message)
end

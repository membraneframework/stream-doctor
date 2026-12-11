defmodule StreamDoctor.Probe.Video.FrameMatcher do
  @moduledoc false

  alias StreamDoctor.Native

  @opaque t :: reference()
  @opaque references :: reference()

  @spec references() :: references()
  defdelegate references(), to: Native, as: :references_new

  @spec new(references()) :: t()
  defdelegate new(references), to: Native, as: :matcher_new

  @spec describe(binary(), pos_integer(), pos_integer()) :: binary()
  defdelegate describe(frame, width, height), to: Native, as: :wide_thumbnail

  @spec add_reference(references(), non_neg_integer(), binary()) :: :ok
  defdelegate add_reference(references, index, wide), to: Native, as: :references_insert

  @spec observe(t(), binary(), integer()) :: [{integer(), non_neg_integer()}]
  defdelegate observe(matcher, wide, tag), to: Native, as: :matcher_observe

  @spec finish(t()) :: [{integer(), non_neg_integer()}]
  defdelegate finish(matcher), to: Native, as: :matcher_finish
end

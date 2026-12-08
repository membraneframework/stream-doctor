defmodule StreamDoctor.Metric.Distribution do
  @moduledoc """
  Smallest, largest and upper median of integer samples, kept as a count per value so that a
  whole session's samples take as much memory as their distinct values.
  """

  @enforce_keys [:counts, :n]
  defstruct @enforce_keys

  @opaque t :: %__MODULE__{counts: %{integer() => pos_integer()}, n: non_neg_integer()}

  @spec new() :: t()
  def new do
    %__MODULE__{counts: %{}, n: 0}
  end

  @spec add(t(), integer()) :: t()
  def add(%__MODULE__{} = distribution, value) do
    %{
      distribution
      | counts: Map.update(distribution.counts, value, 1, &(&1 + 1)),
        n: distribution.n + 1
    }
  end

  @doc "Takes back one sample of `value`, which must have been added."
  @spec remove(t(), integer()) :: t()
  def remove(%__MODULE__{counts: counts} = distribution, value) do
    counts =
      case Map.fetch!(counts, value) do
        1 -> Map.delete(counts, value)
        count -> %{counts | value => count - 1}
      end

    %{distribution | counts: counts, n: distribution.n - 1}
  end

  @spec summary(t()) :: %{min: integer(), max: integer(), median: integer()} | nil
  def summary(%__MODULE__{n: 0}) do
    nil
  end

  def summary(%__MODULE__{} = distribution) do
    sorted = Enum.sort(distribution.counts)
    {min, _count} = List.first(sorted)
    {max, _count} = List.last(sorted)
    %{min: min, max: max, median: median(sorted, div(distribution.n, 2))}
  end

  @doc "Like `summary/1`, but an empty distribution has each field `nil`."
  @spec summary_with_nils(t()) :: %{
          min: integer() | nil,
          max: integer() | nil,
          median: integer() | nil
        }
  def summary_with_nils(%__MODULE__{n: 0}) do
    %{min: nil, max: nil, median: nil}
  end

  def summary_with_nils(%__MODULE__{} = distribution) do
    summary(distribution)
  end

  defp median(sorted, index) do
    Enum.reduce_while(sorted, 0, fn {value, count}, before ->
      if before + count > index, do: {:halt, value}, else: {:cont, before + count}
    end)
  end
end

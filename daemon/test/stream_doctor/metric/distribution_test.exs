defmodule StreamDoctor.Metric.DistributionTest do
  use ExUnit.Case, async: true

  alias StreamDoctor.Metric.Distribution

  defp of(values), do: Enum.reduce(values, Distribution.new(), &Distribution.add(&2, &1))

  test "an empty distribution has no summary" do
    assert Distribution.summary(Distribution.new()) == nil
  end

  test "an empty distribution can summarise to nils" do
    assert Distribution.summary_with_nils(Distribution.new()) == %{
             min: nil,
             max: nil,
             median: nil
           }
  end

  test "the median is the upper one, as Enum.at(sorted, div(n, 2)) picks it" do
    for values <- [[7], [3, 1], [5, 1, 3], [4, 1, 3, 2], [-110, -126, -110, -114, -110, -114]] do
      sorted = Enum.sort(values)

      assert Distribution.summary(of(values)) == %{
               min: List.first(sorted),
               max: List.last(sorted),
               median: Enum.at(sorted, div(length(sorted), 2))
             }
    end
  end

  test "removing a sample takes back only one of its repeats" do
    distribution = [10, 20, 20, 30] |> of() |> Distribution.remove(20) |> Distribution.remove(30)

    assert Distribution.summary(distribution) == %{min: 10, max: 20, median: 20}
  end

  test "removing every sample leaves an empty distribution" do
    assert [5] |> of() |> Distribution.remove(5) == Distribution.new()
  end
end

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
             median: nil,
             avg: nil,
             std_dev: nil
           }
  end

  test "a distribution summarises with its recent samples, an empty one to nil" do
    assert Distribution.summary_with_recent(Distribution.new(), []) == nil

    assert %{min: 1, max: 3, recent: [3, 1]} =
             [1, 3] |> of() |> Distribution.summary_with_recent([3, 1])
  end

  test "the median is the upper one, as Enum.at(sorted, div(n, 2)) picks it" do
    for values <- [[7], [3, 1], [5, 1, 3], [4, 1, 3, 2], [-110, -126, -110, -114, -110, -114]] do
      sorted = Enum.sort(values)

      assert values |> of() |> Distribution.summary() |> Map.take([:min, :max, :median]) == %{
               min: List.first(sorted),
               max: List.last(sorted),
               median: Enum.at(sorted, div(length(sorted), 2))
             }
    end
  end

  test "removing a sample takes back only one of its repeats" do
    distribution = [10, 20, 20, 30] |> of() |> Distribution.remove(20) |> Distribution.remove(30)

    assert Distribution.summary(distribution) == %{
             min: 10,
             max: 20,
             median: 20,
             avg: 15.0,
             std_dev: 5.0
           }
  end

  test "avg and std_dev are of the whole population, to one decimal" do
    assert %{avg: 5.0, std_dev: 2.0} = Distribution.summary(of([2, 4, 4, 4, 5, 5, 7, 9]))
    assert %{avg: 1.7, std_dev: 0.5} = Distribution.summary(of([1, 2, 2]))
  end

  test "removing every sample leaves an empty distribution" do
    assert [5] |> of() |> Distribution.remove(5) == Distribution.new()
  end
end

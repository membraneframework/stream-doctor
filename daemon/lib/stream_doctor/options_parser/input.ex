defmodule StreamDoctor.OptionsParser.Input do
  @moduledoc """
  Turns the `input` field of a streamer request into what the streamer pipeline needs to build
  its input, rejecting anything it cannot honour before the pipeline starts.
  """

  alias StreamDoctor.OptionsParser.Options
  alias StreamDoctor.OptionsParser.Input.Synthetic

  @type method :: :markers | :fingerprint
  @type source :: {:file, String.t()} | {:synthetic, Synthetic.t()}
  @type t :: %{source: source(), method: method()}

  @scope "input"

  defp schema do
    [
      file: [type: :string],
      synthetic: [type: {:custom, Synthetic, :object, []}],
      method: [type: {:in, [:markers, :fingerprint]}, default: :markers]
    ]
  end

  @spec parse(term()) :: {:ok, t()} | {:error, String.t()}
  def parse(config) do
    with {:ok, input} <- Options.validate(config, schema(), @scope),
         {:ok, source} <- source(Map.get(input, :file), Map.get(input, :synthetic)) do
      with_method(source, input.method)
    end
  end

  defp with_method({:synthetic, _config}, :fingerprint) do
    {:error, "method fingerprint takes a file, a synthetic input is sent with markers"}
  end

  defp with_method(source, method), do: {:ok, %{source: source, method: method}}

  defp source(nil, nil) do
    {:error, ~s(input must name either file or synthetic, like {"file": "clip.mp4"})}
  end

  defp source(file, synthetic) when file != nil and synthetic != nil do
    {:error, "input takes either file or synthetic, not both"}
  end

  defp source(file, nil), do: {:ok, {:file, file}}

  defp source(nil, synthetic) do
    with {:ok, config} <- Synthetic.parse(synthetic) do
      {:ok, {:synthetic, config}}
    end
  end

  @spec summary(t()) ::
          %{file: String.t(), method: method()} | %{synthetic: Synthetic.t(), method: method()}
  def summary(%{source: {kind, value}, method: method}), do: %{kind => value, method: method}
end

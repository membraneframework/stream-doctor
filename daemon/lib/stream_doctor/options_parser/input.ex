defmodule StreamDoctor.OptionsParser.Input do
  @moduledoc """
  Turns the `input` field of a streamer request into what the streamer pipeline needs to build
  its input, rejecting anything it cannot honour before the pipeline starts.
  """

  alias StreamDoctor.OptionsParser.Options
  alias StreamDoctor.OptionsParser.Input.Synthetic

  @type method :: :markers | :fingerprint
  @type t :: {:file, String.t(), method()} | {:synthetic, Synthetic.t()}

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
    with {:ok, fields} <- Options.validate(config, schema(), @scope) do
      input(Map.get(fields, :file), Map.get(fields, :synthetic), fields.method)
    end
  end

  defp input(nil, nil, _method) do
    {:error, ~s(input must name either file or synthetic, like {"file": "clip.mp4"})}
  end

  defp input(file, synthetic, _method) when file != nil and synthetic != nil do
    {:error, "input takes either file or synthetic, not both"}
  end

  defp input(file, nil, method), do: {:ok, {:file, file, method}}

  defp input(nil, _synthetic, :fingerprint) do
    {:error, "method fingerprint takes a file, a synthetic input is sent with markers"}
  end

  defp input(nil, synthetic, :markers) do
    with {:ok, config} <- Synthetic.parse(synthetic) do
      {:ok, {:synthetic, config}}
    end
  end

  @spec summary(t()) ::
          %{file: String.t(), method: method()} | %{synthetic: Synthetic.t(), method: :markers}
  def summary({:file, path, method}), do: %{file: path, method: method}
  def summary({:synthetic, config}), do: %{synthetic: config, method: :markers}
end

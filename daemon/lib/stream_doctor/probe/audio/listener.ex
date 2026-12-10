defmodule StreamDoctor.Probe.Audio.Listener do
  @moduledoc false

  alias StreamDoctor.Probe.Audio.Fingerprint

  @sample_rate 48_000
  @kept_samples 10 * @sample_rate
  @max_stamp_error Membrane.Time.milliseconds(100)

  @opaque t :: %__MODULE__{}

  defstruct [:native, samples: 0, anchors: []]

  @spec new(Fingerprint.references()) :: t()
  def new(references), do: %__MODULE__{native: Fingerprint.listener(references)}

  @spec observe(t(), binary(), Membrane.Time.t() | nil) ::
          {[{non_neg_integer(), Membrane.Time.t() | nil}], t()}
  def observe(listener, payload, pts) do
    found = Fingerprint.listen(listener.native, payload)

    anchors =
      if pts && !continues?(listener, pts),
        do: [{listener.samples, pts} | listener.anchors],
        else: listener.anchors

    samples = listener.samples + div(byte_size(payload), 2)

    {recent, older} =
      Enum.split_while(anchors, fn {first, _pts} -> first > samples - @kept_samples end)

    anchors = recent ++ Enum.take(older, 1)
    listener = %{listener | samples: samples, anchors: anchors}
    {to_pts(found, listener), listener}
  end

  @spec finish(t()) :: [{non_neg_integer(), Membrane.Time.t() | nil}]
  def finish(listener), do: to_pts(Fingerprint.finish(listener.native), listener)

  defp continues?(%{anchors: []}, _pts), do: false

  defp continues?(listener, pts),
    do: abs(pts_at(listener.anchors, listener.samples) - pts) <= @max_stamp_error

  defp to_pts(found, listener) do
    for {symbol, position} <- found, do: {symbol, pts_at(listener.anchors, position)}
  end

  defp pts_at([], _position), do: nil

  defp pts_at(anchors, position) do
    {first, pts} = Enum.find(anchors, List.last(anchors), fn {first, _} -> first <= position end)
    pts + round((position - first) * Membrane.Time.second() / @sample_rate)
  end
end

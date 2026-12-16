defmodule NervesHub.Anomalies.Metric do
  @moduledoc """
  One metric anomalies watch in a product, kept in the product's
  `anomaly_metrics` list and saved whole by `NervesHub.Anomalies.save_metrics/3`.

    * `key`: the metric's name, as devices report it.
    * `direction`: `:up` when a rise is the problem, `:down` when a fall is.
    * `min_change`: the least a 15-minute mean has to be past the edge of a
      device's usual range to count, in the metric's own unit, so a narrow
      range doesn't make a small move look like a change.
    * `resolution`: the step the metric moves in, the narrowest a usual range
      is taken to be, so a flat range still has a width. Never more than
      `min_change` (`NervesHub.Anomalies.resolution_for/3`). Not shown to a
      person.
    * `step`: the step its readings moved in when it was added, kept because
      `resolution` is held to the minimum change, so raising the minimum
      change later gives the resolution back. 0 where the readings differed
      only by float noise. A metric saved before steps were kept has none.
      Not shown to a person, and not given to other applications.

  A product that never chose its own list watches
  `NervesHub.Anomalies.default_metrics/0`.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias NervesHub.Helpers.JSONB

  @type t :: %__MODULE__{
          key: String.t(),
          direction: :up | :down,
          resolution: float(),
          min_change: float(),
          step: float() | nil
        }

  # Metrics longer than this are dropped as they're reported
  # (`NervesHub.Devices.Metrics`), so no device has one.
  @max_key_bytes 64

  # No reading is this large either way (`NervesHub.Anomalies.BasicDetector`
  # leaves them out), so neither number needs to be.
  @largest_number 1.0e15

  @primary_key false
  embedded_schema do
    field(:key, :string)
    field(:direction, Ecto.Enum, values: [:up, :down], default: :up)
    field(:resolution, :float)
    field(:min_change, :float)
    field(:step, :float)
  end

  @doc "A metric from a person's choices, checked."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = metric, params) do
    metric
    |> cast(params, [:key, :direction, :resolution, :min_change, :step])
    |> validate_required([:key, :direction, :resolution, :min_change])
    |> validate_length(:key, max: @max_key_bytes, count: :bytes)
    |> validate_change(:key, fn :key, key ->
      if JSONB.storable?(key), do: [], else: [key: "isn't a metric name"]
    end)
    |> validate_number(:resolution, greater_than: 0, less_than: @largest_number)
    |> validate_number(:min_change, greater_than: 0, less_than: @largest_number)
    |> validate_number(:step, greater_than_or_equal_to: 0, less_than: @largest_number)
  end

  @doc "The metric as a plain map, for another application in the cluster."
  @spec to_map(t()) :: %{key: String.t(), direction: :up | :down, resolution: float(), min_change: float()}
  def to_map(%__MODULE__{} = metric), do: Map.take(metric, [:key, :direction, :resolution, :min_change])
end

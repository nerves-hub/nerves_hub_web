defmodule NervesHub.Insights.OutlierMetric do
  @moduledoc """
  One metric a product's devices are compared on with their peers, and how
  far a device has to be from them before it's flagged. Kept in the
  product's `outlier_metric_settings` and saved whole by
  `NervesHub.Anomalies.save_outliers/3`.

    * `key`: the metric's name, as devices report it.
    * `direction`: which way counts. `:higher` flags a device above its
      peers, `:lower` one below them, `:either` both.
    * `min_difference`: the least a device has to be from its group's median
      that way, in the metric's own unit (points for a percentage), as well
      as 4 spreads. Nil for no minimum, which flags on spreads alone.

  An hour counts toward an outlier only when it passes both, so a group whose
  devices all read alike can't make a small difference look far out.
  `NervesHub.Insights.Outliers.default_setting/1` gives a metric's defaults.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias NervesHub.Helpers.JSONB

  @type direction() :: :higher | :lower | :either

  @type t :: %__MODULE__{key: String.t(), direction: direction(), min_difference: float() | nil}

  @directions [:higher, :lower, :either]

  # No reading this large either way is compared (`Outliers`), so no
  # minimum needs to be.
  @largest_number 1.0e15

  @primary_key false
  embedded_schema do
    field(:key, :string)
    field(:direction, Ecto.Enum, values: @directions, default: :either)
    field(:min_difference, :float)
  end

  @doc "The ways a metric can be flagged, in the order they're offered."
  @spec directions() :: [direction(), ...]
  def directions(), do: @directions

  @doc "A metric's settings from a person's choices, checked. A minimum of 0 is none."
  @spec changeset(t() | %__MODULE__{key: nil}, map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = metric, params) do
    metric
    |> cast(params, [:key, :direction, :min_difference])
    |> update_change(:min_difference, &if(&1 != 0, do: &1))
    |> validate_required([:key, :direction])
    |> validate_length(:key, min: 1, max: 255, count: :bytes)
    |> validate_change(:key, fn :key, key ->
      if JSONB.storable?(key), do: [], else: [key: "isn't a metric name"]
    end)
    |> validate_number(:min_difference, greater_than: 0, less_than: @largest_number)
  end

  @doc "Whether `metric` flags a device that's above (`:high`) or below (`:low`) its peers."
  @spec flags?(t(), :high | :low) :: boolean()
  def flags?(%__MODULE__{direction: direction}, :high), do: direction in [:higher, :either]
  def flags?(%__MODULE__{direction: direction}, :low), do: direction in [:lower, :either]
end

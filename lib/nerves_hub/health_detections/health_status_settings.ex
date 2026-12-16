defmodule NervesHub.HealthDetections.HealthStatusSettings do
  @moduledoc """
  What each kind of detection counts as toward a device's health status in
  a product.

  A threshold counts as soon as it opens: at its warning level as
  `threshold_warning` and at its alert level as `threshold_alert`. A
  flapping connection, failing updates, an anomaly and an outlier count once
  confirmed, as `flapping`, `update_failure`, `anomaly` and `outlier`, or
  not at all (`:none`). A product whose members never changed them has the
  defaults: thresholds as Warning and Unhealthy, flapping and failing
  updates as Warning, and anomalies and outliers as nothing.

  An alarm counts once confirmed too, as its name's rule says in the
  product's `AlarmSettings`, which aren't kept here. `alarms` carries them
  for `NervesHub.HealthDetections.Status.counting/1`, and is never stored.

  Stored in `products.health_status`, which changes through
  `NervesHub.HealthDetections.save_health_status/3` alone.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias NervesHub.HealthDetections.AlarmSettings

  @type level() :: :warning | :unhealthy
  @type t :: %__MODULE__{
          threshold_warning: level(),
          threshold_alert: level(),
          flapping: level() | :none,
          update_failure: level() | :none,
          anomaly: level() | :none,
          outlier: level() | :none,
          alarms: AlarmSettings.t()
        }

  @typedoc "A setting's name: the kind of detection it's for, as `kinds/0` lists them."
  @type kind() :: :threshold_warning | :threshold_alert | :flapping | :update_failure | :anomaly | :outlier

  @kinds [:threshold_warning, :threshold_alert, :flapping, :update_failure, :anomaly, :outlier]

  @primary_key false
  embedded_schema do
    field(:threshold_warning, Ecto.Enum, values: [:warning, :unhealthy], default: :warning)
    field(:threshold_alert, Ecto.Enum, values: [:warning, :unhealthy], default: :unhealthy)
    field(:flapping, Ecto.Enum, values: [:none, :warning, :unhealthy], default: :warning)
    field(:update_failure, Ecto.Enum, values: [:none, :warning, :unhealthy], default: :warning)
    field(:anomaly, Ecto.Enum, values: [:none, :warning, :unhealthy], default: :none)
    field(:outlier, Ecto.Enum, values: [:none, :warning, :unhealthy], default: :none)
    field(:alarms, :any, virtual: true, default: %AlarmSettings{})
  end

  @doc "Each setting, in the order the settings page lists them."
  @spec kinds() :: [kind(), ...]
  def kinds(), do: @kinds

  @doc "What a setting can be: a threshold always counts, the rest can count for nothing."
  @spec choices(kind()) :: [level() | :none, ...]
  def choices(kind) when kind in [:threshold_warning, :threshold_alert], do: [:warning, :unhealthy]
  def choices(kind) when kind in [:flapping, :update_failure, :anomaly, :outlier], do: [:none, :warning, :unhealthy]

  @doc "Checks the settings: each one among its `choices/1`."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = settings, attrs) do
    settings
    |> cast(attrs, @kinds)
    |> validate_required(@kinds)
  end
end

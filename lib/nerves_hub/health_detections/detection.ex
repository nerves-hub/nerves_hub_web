defmodule NervesHub.HealthDetections.Detection do
  @moduledoc """
  One health detection: something wrong with a device that a detector found, from when it was raised until it ended.

  Detections are rows of `device_health_detections`, and each says which kind
  it is (`kind`). Anomalies and outliers are read through
  `NervesHub.Anomalies.Anomaly`; this schema is for the kinds the platform's
  own detectors in `NervesHub.HealthDetections` raise: `:flapping`, a device
  that keeps dropping its connection and coming back, and `:threshold`, a
  device's metric over a threshold of its health profile.

  A detection is raised as `:suspected` and becomes `:confirmed` once it has
  held. It ends `:recovered` when the device settled, `:dismissed` when a
  person said what it was (`feedback`, and an optional `note`),
  `:switched_off` when its product stopped looking for it, or `:moved` when
  the device moved to another product. Only one is open per device, `key`
  and detector, which a partial unique index on `(device_id, key, detector)
  WHERE ended_at IS NULL` keeps.

  A flapping detection keeps:

    * `started_at`: the first drop of the burst that raised it, and
      `detected_at` the drop that made it a burst;
    * `latest`: how many times the device has dropped since it started, and
      `last_outside_at` when it last dropped;
    * `peak`: the most drops it had within one window of the product's
      settings;
    * `typical`: how many times a day the device dropped over the 7 days
      before, with `usual_low` 0 and `usual_high` the same;
    * `latest_at`: when a check last changed it;
    * in `metadata`, `"drops"`, the times of the drops in its last day as
      Unix seconds (`drops/1`), and `"interface"`, the network the last
      dropped connection was on (`interface/1`).

  A dismissed detection keeps its device quiet: the detector raises nothing
  new for it until it settles again, at `cleared_at`.

  A threshold detection is `:confirmed` from the start: it opens on the
  health evaluation's verdict, which has already judged the metric over a
  threshold, from a window of readings or, for the legacy check, the report
  alone. It keeps:

    * `key`: the metric, and `direction` `:up` when high is unhealthy, `:down`
      when low is;
    * `level`: `:warning` or `:unhealthy`, which moves on the same row while
      the metric stays over its warning threshold;
    * `started_at`: when it engaged, and `latest_at` when its level or
      thresholds last changed;
    * in `metadata`, `"levels"`, its level changes as `[unix_seconds, level]`,
      oldest first (`levels/1`), and `"warning"` and `"alert"`, the metric's
      thresholds when it last changed.

  It ends `:recovered` when the metric is back within its warning
  threshold, `:offline` when the device reports none of it in its window,
  `:switched_off` when the metric leaves the device's health profile, or
  `:moved`.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias NervesHub.Accounts.Org
  alias NervesHub.Accounts.User
  alias NervesHub.Devices.Device
  alias NervesHub.Products.Product

  @type t :: %__MODULE__{}

  @kinds [:anomaly, :outlier, :flapping, :threshold, :update_failure]
  @stages [:suspected, :confirmed]
  @end_reasons [:recovered, :reset, :offline, :dismissed, :switched_off, :moved]
  @feedback [:expected, :not_a_problem]

  @note_max_length 280

  schema "device_health_detections" do
    belongs_to(:org, Org)
    belongs_to(:product, Product)
    belongs_to(:device, Device)

    field(:kind, Ecto.Enum, values: @kinds)
    field(:key, :string)
    field(:direction, Ecto.Enum, values: [:up, :down], default: :up)
    field(:detector, :string)
    field(:detector_version, :string)

    field(:stage, Ecto.Enum, values: @stages, default: :suspected)
    field(:level, Ecto.Enum, values: [:warning, :unhealthy])
    field(:started_at, :utc_datetime)
    field(:detected_at, :utc_datetime)
    field(:confirmed_at, :utc_datetime)

    field(:usual_low, :float)
    field(:typical, :float)
    field(:usual_high, :float)

    field(:latest, :float)
    field(:latest_at, :utc_datetime)
    field(:peak, :float)
    field(:last_outside_at, :utc_datetime)

    field(:ended_at, :utc_datetime)
    field(:end_reason, Ecto.Enum, values: @end_reasons)
    field(:cleared_at, :utc_datetime)

    field(:feedback, Ecto.Enum, values: @feedback)
    belongs_to(:feedback_by, User)
    field(:feedback_at, :utc_datetime)
    field(:note, :string)

    field(:metadata, :map, default: %{})

    timestamps()
  end

  @doc "The longest note a dismissal can carry."
  @spec note_max_length() :: 280
  def note_max_length(), do: @note_max_length

  @doc """
  Ends an open detection as `:dismissed` by `user`, with what they said it
  was (`:expected` or `:not_a_problem`) and an optional note.
  """
  @spec dismiss_changeset(t(), User.t(), map()) :: Ecto.Changeset.t()
  def dismiss_changeset(%__MODULE__{} = detection, %User{} = user, attrs) do
    now = DateTime.utc_now(:second)

    detection
    |> cast(attrs, [:feedback, :note])
    |> validate_required([:feedback])
    |> update_change(:note, &blank_to_nil/1)
    |> validate_length(:note, max: @note_max_length)
    |> change(ended_at: now, end_reason: :dismissed, feedback_by_id: user.id, feedback_at: now)
  end

  defp blank_to_nil(note) do
    case String.trim(note) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  @doc "The times of a flapping detection's drops in its last day, oldest first."
  @spec drops(t()) :: [DateTime.t()]
  def drops(%__MODULE__{metadata: %{"drops" => drops}}) when is_list(drops) do
    for seconds <- drops, is_integer(seconds), do: DateTime.from_unix!(seconds)
  end

  def drops(%__MODULE__{}), do: []

  @doc """
  The network a flapping detection's device last dropped a connection on, as
  connection history names it (`"wifi"`, `"ethernet"`, `"cellular"`), or nil
  where it wasn't known.
  """
  @spec interface(t()) :: String.t() | nil
  def interface(%__MODULE__{metadata: %{"interface" => interface}})
      when is_binary(interface) and interface not in ["", "unknown"], do: interface

  def interface(%__MODULE__{}), do: nil

  @doc """
  A threshold detection's level changes, oldest first: when each began and the level it changed to.

  The first is when it engaged, unless it changed level so often that the
  oldest were dropped. A detection with no `"levels"` gives `[]`, and an
  entry that isn't a time and a level is skipped.
  """
  @spec levels(t()) :: [{DateTime.t(), :warning | :unhealthy}]
  def levels(%__MODULE__{metadata: %{"levels" => levels}}) when is_list(levels) do
    for [seconds, level] when is_integer(seconds) and level in ["warning", "unhealthy"] <- levels do
      {DateTime.from_unix!(seconds), String.to_existing_atom(level)}
    end
  end

  def levels(%__MODULE__{}), do: []
end

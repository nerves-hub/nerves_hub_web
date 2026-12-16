defmodule NervesHub.HealthDetections.Detection do
  @moduledoc """
  One health detection: something wrong with a device that a detector found, from when it was raised until it ended.

  Detections are rows of `device_health_detections`, and each says which kind
  it is (`kind`). Anomalies and outliers are read through
  `NervesHub.Anomalies.Anomaly`; this schema is for the kinds the platform's
  own detectors in `NervesHub.HealthDetections` raise: `:flapping`, a device
  that keeps dropping its connection and coming back, `:threshold`, a
  device's metric over a threshold of its health profile, `:update_failure`,
  a device that keeps failing to take the firmware it's sent, and `:alarm`,
  an alarm the device raised.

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

  A failing updates detection (`NervesHub.HealthDetections.UpdateFailureDetector`)
  opens at a device's first failed update and is confirmed once enough have
  failed in a row (`UpdateFailureSettings`). It keeps:

    * `started_at` and `detected_at`: when the first failure ended,
      `confirmed_at` the one that confirmed it, and `latest_at` and
      `last_outside_at` the latest;
    * `latest`: how many updates have failed in a row since it opened;
    * in `metadata`, `"failures"`, each failure's time as Unix seconds and
      how it failed, oldest first (`update_failures/1`); `"counts"`, how
      many failed each way; `"target"`, the firmware the latest failure was
      to, and `"targets"` the last 10 the run was sent; `"source"`, the
      firmware the device was on; `"deployment_id"`, the group that sent
      the latest; and `"reason"` and `"progress"`, what the device said
      and how far it had got (`update_failure/1`).

  It ends `:recovered` when the device takes firmware, `:reset` when its
  group no longer has firmware for it to take, `:switched_off` or `:moved`.
  A dismissed one keeps its device quiet until it takes firmware or is sent
  different firmware.

  An alarm detection is one episode of an alarm on a device, from its first
  raise until it has stayed clear for its product's `clear_minutes`
  (`AlarmSettings`): a raise before then carries the same row on. It keeps:

    * `key`: the alarm's name;
    * `started_at` and `detected_at`: its first raise, by the device's clock
      where it gave a believable time;
    * `latest`: how many times it has been raised since it started, and
      `last_outside_at` its latest raise;
    * `latest_at`: when it was last raised or cleared, so while it's clear,
      when it cleared;
    * in `metadata`, `"raised"`, whether the alarm is raised now,
      `"description"`, what the device said about it at its latest raise,
      and `"edges"`, its raises and clears as `[unix_seconds, "raised" |
      "cleared"]`, oldest first (`edges/1`).

  It ends `:recovered`, `:dismissed` or `:moved`. A dismissed one keeps its
  alarm quiet on that device until the alarm has stayed clear for
  `clear_minutes` (`cleared_at`), and keeps its edges until then.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias NervesHub.Accounts.Org
  alias NervesHub.Accounts.User
  alias NervesHub.Devices.Device
  alias NervesHub.Products.Product

  @type t :: %__MODULE__{}

  @kinds [:anomaly, :outlier, :flapping, :threshold, :update_failure, :alarm]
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

  @typedoc """
  How an update failed: the device reported it `failed`, it timed out
  (`expired`), the device came back still on other firmware (`abandoned`),
  or it did after booting the new firmware, which reverted (`reverted`).
  """
  @type update_failure_how :: :failed | :expired | :abandoned | :reverted

  @update_failure_hows %{
    "failed" => :failed,
    "expired" => :expired,
    "abandoned" => :abandoned,
    "reverted" => :reverted
  }

  @doc """
  A failing updates detection's failures, oldest first: when each ended and
  how.

  Only the latest are kept, so a long run has fewer than `latest`.
  """
  @spec update_failures(t()) :: [{DateTime.t(), update_failure_how()}]
  def update_failures(%__MODULE__{metadata: %{"failures" => failures}}) when is_list(failures) do
    for [seconds, how] when is_integer(seconds) and is_map_key(@update_failure_hows, how) <- failures do
      {DateTime.from_unix!(seconds), Map.fetch!(@update_failure_hows, how)}
    end
  end

  def update_failures(%__MODULE__{}), do: []

  @doc """
  Which failure in a row confirmed a failing updates detection, as in
  "confirmed at the 3rd", or nil where that isn't known: one not confirmed,
  or one that failed so often since that the failure which confirmed it is
  no longer kept.
  """
  @spec confirmed_at_failure(t()) :: pos_integer() | nil
  def confirmed_at_failure(
        %__MODULE__{kind: :update_failure, confirmed_at: %DateTime{} = confirmed_at, latest: latest} = detection
      )
      when is_number(latest) do
    failures = update_failures(detection)
    since = Enum.count(failures, fn {at, _how} -> DateTime.after?(at, confirmed_at) end)

    # The failures are kept from the latest back, so those since are all
    # there only while one from before is too.
    at = trunc(latest) - since
    if since < length(failures) and at > 0, do: at
  end

  def confirmed_at_failure(%__MODULE__{}), do: nil

  @typedoc """
  What a failing updates detection says about its latest failure: the
  firmware it was to and the device was on, each `%{uuid, version}` or nil,
  how it failed, what the device said, how far it had got in percent, and
  the deployment group that sent it.
  """
  @type update_failure :: %{
          target: %{uuid: String.t(), version: String.t() | nil} | nil,
          source: %{uuid: String.t(), version: String.t() | nil} | nil,
          how: update_failure_how() | nil,
          reason: String.t() | nil,
          progress: non_neg_integer() | nil,
          deployment_id: pos_integer() | nil,
          counts: %{update_failure_how() => non_neg_integer()}
        }

  @doc "What a failing updates detection says about its latest failure, and how many failed each way."
  @spec update_failure(t()) :: update_failure()
  def update_failure(%__MODULE__{metadata: metadata}) do
    metadata = metadata || %{}

    %{
      target: firmware_ref(metadata["target"]),
      source: firmware_ref(metadata["source"]),
      how: Map.get(@update_failure_hows, metadata["how"]),
      reason: if(is_binary(metadata["reason"]), do: metadata["reason"]),
      progress: if(is_integer(metadata["progress"]), do: metadata["progress"]),
      deployment_id: if(is_integer(metadata["deployment_id"]), do: metadata["deployment_id"]),
      counts:
        Map.new(@update_failure_hows, fn {name, how} ->
          {how, if(is_integer(metadata["counts"][name]), do: metadata["counts"][name], else: 0)}
        end)
    }
  end

  defp firmware_ref(%{"uuid" => uuid} = ref) when is_binary(uuid),
    do: %{uuid: uuid, version: if(is_binary(ref["version"]), do: ref["version"])}

  defp firmware_ref(_ref), do: nil

  @doc """
  An alarm detection's raises and clears, oldest first: when each happened
  and which it was. An entry that isn't a time and an edge is skipped.
  """
  @spec edges(t()) :: [{DateTime.t(), :raised | :cleared}]
  def edges(%__MODULE__{metadata: %{"edges" => edges}}) when is_list(edges) do
    for [seconds, edge] when is_integer(seconds) and edge in ["raised", "cleared"] <- edges do
      {DateTime.from_unix!(seconds), String.to_existing_atom(edge)}
    end
  end

  def edges(%__MODULE__{}), do: []

  @doc "Whether an alarm detection's alarm is raised now."
  @spec raised?(t()) :: boolean()
  def raised?(%__MODULE__{metadata: %{"raised" => raised}}), do: raised == true
  def raised?(%__MODULE__{}), do: false

  @doc "What the device said about an alarm detection's alarm at its latest raise, or nil."
  @spec description(t()) :: String.t() | nil
  def description(%__MODULE__{metadata: %{"description" => description}}) when is_binary(description), do: description

  def description(%__MODULE__{}), do: nil
end

defmodule NervesHub.Anomalies.Anomaly do
  @moduledoc """
  One episode of a device's metric leaving its usual range.

  The range is the device's own for its own detectors, and its peers' for
  the peers detector (`NervesHub.Anomalies.PeersDetector`), whose episodes
  go `:up` or `:down`.

  A detector raises it as `:suspected`, and it becomes `:confirmed` once it has
  held for a while. It ends one of six ways (`end_reasons/0`):

    * `:recovered`: the metric came back inside the range it left;
    * `:reset`: the device moved to other firmware, so the range no longer
      applies;
    * `:offline`: the device stopped reporting;
    * `:dismissed`: a person said what it was (`feedback`);
    * `:switched_off`: its product's anomalies were switched off, or for the
      peers detector outliers for its product or the platform, so nothing
      would judge it again;
    * `:moved`: the device moved to another product, which judges it from its
      own readings.

  Once it has ended, other than by a dismissal, which already says what it
  was, a person can say whether it was useful (`rating`), from the Anomalies
  tab of the product's Health signals page.

  The range it left (`usual_low`, `typical`, `usual_high`) is copied when it's
  raised and never changes. A range worked out again later takes in the rise,
  and would make the episode look recovered.

  Only one episode is open per device, metric and detector, which a partial
  unique index on `(device_id, key, detector) WHERE ended_at IS NULL` keeps.

  An outlier a person dismissed keeps its device and metric quiet: the peers
  detector raises nothing new for them until the device is back with its
  peers, is on other firmware, or its product's outliers or anomalies are
  switched off, at `cleared_at`.

  Episodes are rows of `device_health_detections`, which is to keep other
  kinds of detection beside them. Each says which kind it is (`kind`): an
  `:anomaly`, or an `:outlier` from the peers detector. `kinds/0` is every
  kind this schema reads, and `NervesHub.Anomalies` reads no other.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias NervesHub.Accounts.Org
  alias NervesHub.Accounts.User
  alias NervesHub.Anomalies.PeersDetector
  alias NervesHub.Devices.Device
  alias NervesHub.Helpers.JSONB
  alias NervesHub.Products.Product

  @type t :: %__MODULE__{}

  @kinds [:anomaly, :outlier]
  @stages [:suspected, :confirmed]
  @end_reasons [:recovered, :reset, :offline, :dismissed, :switched_off, :moved]
  @feedback [:expected, :not_a_problem]
  @ratings [:useful, :not_useful]

  @note_max_length 280

  # A detector's own evidence, kept small.
  @metadata_max_bytes 4_096

  schema "device_health_detections" do
    belongs_to(:org, Org)
    belongs_to(:product, Product)
    belongs_to(:device, Device)

    field(:kind, Ecto.Enum, values: @kinds, default: :anomaly)
    field(:key, :string)
    field(:direction, Ecto.Enum, values: [:up, :down], default: :up)
    field(:detector, :string)
    field(:detector_version, :string)

    field(:stage, Ecto.Enum, values: @stages, default: :suspected)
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

    field(:firmware_uuid, Ecto.UUID)

    field(:ended_at, :utc_datetime)
    field(:end_reason, Ecto.Enum, values: @end_reasons)
    field(:cleared_at, :utc_datetime)

    field(:feedback, Ecto.Enum, values: @feedback)
    belongs_to(:feedback_by, User)
    field(:feedback_at, :utc_datetime)
    field(:note, :string)

    field(:rating, Ecto.Enum, values: @ratings)
    belongs_to(:rated_by, User)
    field(:rated_at, :utc_datetime)

    field(:metadata, :map, default: %{})

    timestamps()
  end

  @doc "The kinds of detection this schema reads: a device's own anomalies, and how it's unlike its peers."
  @spec kinds() :: [:anomaly | :outlier, ...]
  def kinds(), do: @kinds

  @doc "The stages an open anomaly moves through."
  @spec stages() :: [:suspected | :confirmed, ...]
  def stages(), do: @stages

  @doc "How an anomaly can end."
  @spec end_reasons() :: [:recovered | :reset | :offline | :dismissed | :switched_off | :moved, ...]
  def end_reasons(), do: @end_reasons

  @doc "What a person can say an anomaly was, when dismissing it."
  @spec feedback() :: [:expected | :not_a_problem, ...]
  def feedback(), do: @feedback

  @doc "What a person can say of an anomaly that has ended: whether it was useful."
  @spec ratings() :: [:useful | :not_useful, ...]
  def ratings(), do: @ratings

  @doc "The longest note a dismissal can carry."
  @spec note_max_length() :: 280
  def note_max_length(), do: @note_max_length

  @doc """
  A new anomaly, as a detector raises it.

  The org comes from the product, never from `attrs`, and the kind from the
  detector: the peers detector's is an `:outlier`, and any other's an
  `:anomaly`.
  """
  @spec create_changeset(Product.t(), map()) :: Ecto.Changeset.t()
  def create_changeset(%Product{} = product, attrs) do
    %__MODULE__{org_id: product.org_id, product_id: product.id}
    |> cast(attrs, [
      :device_id,
      :key,
      :direction,
      :detector,
      :detector_version,
      :started_at,
      :detected_at,
      :usual_low,
      :typical,
      :usual_high,
      :latest,
      :latest_at,
      :peak,
      :last_outside_at,
      :firmware_uuid,
      :metadata
    ])
    |> validate_required([
      :device_id,
      :key,
      :detector,
      :detector_version,
      :started_at,
      :detected_at,
      :usual_low,
      :typical,
      :usual_high,
      :latest,
      :latest_at,
      :peak,
      :last_outside_at
    ])
    |> put_kind()
    |> validate_metadata()
    |> foreign_key_constraint(:device_id)
  end

  defp put_kind(changeset) do
    kind = if get_field(changeset, :detector) == PeersDetector.detector(), do: :outlier, else: :anomaly
    put_change(changeset, :kind, kind)
  end

  @doc "What a check saw of an open anomaly: its latest mean and its peak."
  @spec check_changeset(t(), map()) :: Ecto.Changeset.t()
  def check_changeset(%__MODULE__{} = anomaly, attrs) do
    anomaly
    |> cast(attrs, [:latest, :latest_at, :peak, :last_outside_at, :metadata])
    |> validate_metadata()
  end

  @doc "An open anomaly that has held long enough to be confirmed."
  @spec confirm_changeset(t(), map()) :: Ecto.Changeset.t()
  def confirm_changeset(%__MODULE__{} = anomaly, attrs) do
    anomaly
    |> check_changeset(attrs)
    |> change(stage: :confirmed)
    |> cast(attrs, [:confirmed_at])
    |> validate_required([:confirmed_at])
  end

  @doc """
  An open anomaly ending, for one of `end_reasons/0` a detector judges: not a
  dismissal, which is a person's, nor a move, which happens to the device.
  Switching off usually happens to the product, but the peers detector also
  judges it, for an outlier a raised minimum difference no longer finds.
  """
  @spec finish_changeset(t(), atom(), map()) :: Ecto.Changeset.t()
  def finish_changeset(%__MODULE__{} = anomaly, reason, attrs)
      when reason in [:recovered, :reset, :offline, :switched_off] do
    anomaly
    |> check_changeset(attrs)
    |> change(end_reason: reason)
    |> cast(attrs, [:ended_at])
    |> validate_required([:ended_at])
  end

  @doc "A person dismissing an open anomaly, saying what it was."
  @spec dismiss_changeset(t(), User.t(), map()) :: Ecto.Changeset.t()
  def dismiss_changeset(%__MODULE__{} = anomaly, %User{} = user, attrs) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    anomaly
    |> cast(attrs, [:feedback, :note])
    |> validate_required([:feedback])
    |> update_change(:note, &String.trim/1)
    |> validate_length(:note, max: @note_max_length)
    |> change(
      end_reason: :dismissed,
      ended_at: now,
      feedback_by_id: user.id,
      feedback_at: now
    )
  end

  @doc """
  A person saying whether an anomaly that has ended was useful.

  `NervesHub.Anomalies.rate/3` refuses one that's open, dismissed (its
  dismissal already says what it was) or already rated before it gets here.
  """
  @spec rate_changeset(t(), User.t(), :useful | :not_useful) :: Ecto.Changeset.t()
  def rate_changeset(%__MODULE__{} = anomaly, %User{} = user, rating) when rating in @ratings do
    change(anomaly,
      rating: rating,
      rated_by_id: user.id,
      rated_at: DateTime.truncate(DateTime.utc_now(), :second)
    )
  end

  defp validate_metadata(changeset) do
    validate_change(changeset, :metadata, fn :metadata, metadata ->
      if JSONB.storable?(metadata) and JSONB.fits?(metadata, @metadata_max_bytes) do
        []
      else
        [metadata: "can't be stored"]
      end
    end)
  end
end

defmodule NervesHub.Products.Product do
  use Ecto.Schema

  import Ecto.Changeset

  alias NervesHub.Accounts.Org
  alias NervesHub.Anomalies.Metric
  alias NervesHub.Archives.Archive
  alias NervesHub.Devices.CACertificate
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.UpdateStat
  alias NervesHub.Extensions.ProductExtensionsSetting
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.Firmwares.UpdateTool
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.FlappingSettings
  alias NervesHub.HealthDetections.HealthStatusSettings
  alias NervesHub.HealthDetections.UpdateFailureSettings
  alias NervesHub.Insights.OutlierMetric
  alias NervesHub.Insights.Outliers
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.Products.CustomHealthMetricsLabel
  alias NervesHub.Products.HealthProfile
  alias NervesHub.Products.Notification
  alias NervesHub.Products.SharedSecretAuth
  alias NervesHub.Scripts.Script

  # `defaults_to_struct` reads FlappingSettings' struct as this compiles, but
  # records no dependency on it, so a new field there would leave a stale
  # default here.
  require AlarmSettings, warn: false
  require FlappingSettings, warn: false
  require HealthStatusSettings, warn: false
  require UpdateFailureSettings, warn: false

  @required_params [:name, :org_id]

  @settings [
    :require_unique_firmware_version,
    :allowed_update_tools,
    :allow_unsigned_esp_idf_firmware,
    :allow_unsigned_atomvm_firmware,
    :default_managed_updates_allowed,
    :outliers_enabled,
    :device_file_days_to_keep
  ]

  @type t :: %__MODULE__{}

  @derive {Phoenix.Param, key: :name}
  schema "products" do
    has_many(:devices, Device, where: [deleted_at: nil])
    has_many(:firmwares, Firmware)
    has_many(:jitp, CACertificate.JITP)
    has_many(:archives, Archive)
    has_many(:scripts, Script)
    has_many(:deployment_groups, DeploymentGroup)
    has_many(:update_stats, UpdateStat, on_delete: :nilify_all)
    has_many(:notifications, Notification, on_delete: :delete_all)
    has_many(:custom_health_metrics_labels, CustomHealthMetricsLabel, on_delete: :delete_all)
    has_many(:health_profiles, HealthProfile, on_delete: :delete_all)

    has_many(:shared_secret_auths, SharedSecretAuth, preload_order: [desc: :deactivated_at, asc: :id])

    belongs_to(:org, Org, where: [deleted_at: nil])

    field(:name, :string)
    field(:deleted_at, :utc_datetime)
    # Defaults to `true` so new products require unique firmware versions; the DB
    # column defaults to `false`, so existing products keep the prior behaviour.
    field(:require_unique_firmware_version, :boolean, default: true)

    # Which firmware formats this product accepts. fwup alone by default; a
    # product accepts another format only once someone opts it in.
    field(:allowed_update_tools, {:array, :string}, default: ["fwup"])

    # Whether a format that *can* arrive unsigned is accepted that way. One field
    # per format rather than a general `allow_unsigned_firmware`, because they
    # are different decisions: an ESP-IDF image with no Secure Boot v2 block and
    # a packbeam with no `nerves_hub/signature` entry are unsigned for unrelated
    # reasons, and a product may reasonably want one and not the other.
    #
    # fwup is deliberately absent. An fwup archive is always verified and no
    # setting changes that.
    field(:allow_unsigned_esp_idf_firmware, :boolean, default: false)
    field(:allow_unsigned_atomvm_firmware, :boolean, default: false)

    # The `managed_updates_allowed` grant a device created in this product starts
    # with. A default only: it gates nothing, and changing it moves no existing
    # device.
    field(:default_managed_updates_allowed, :boolean, default: false)

    # How many days the files its devices send are kept once they're stored
    # (`NervesHub.DeviceFiles.delete_expired/0`).
    field(:device_file_days_to_keep, :integer, default: 30)

    # Whether the product's devices are judged for anomalies, and who sees
    # them (`NervesHub.Anomalies`). Not one of `@settings`: its members switch
    # it only between off and on, and only a server admin sets `:preview`, so
    # it changes through `anomalies_changeset/2` alone.
    field(:anomalies, Ecto.Enum, values: [:off, :preview, :on], default: :off)

    # Whether the product's devices are compared with their peers. Pages ask
    # `NervesHub.Insights.Outliers.enabled?/1` rather than read it, since the
    # platform can switch outliers off for every product too.
    field(:outliers_enabled, :boolean, default: true)

    # The metrics its devices are compared on with their peers, empty until
    # its members choose their own (`NervesHub.Insights.Outliers.metrics/1`
    # gives the defaults then), how each is judged, and the version every
    # save moves on. The names are what a node on the release before
    # `outlier_metric_settings` reads, so they're still written, and still
    # say which metrics are compared: a name with no settings is judged by
    # its defaults (`NervesHub.Insights.Outliers.settings/1`). Not one of
    # `@settings`: saving them ends the open outliers nothing can find any
    # more, so they change through `NervesHub.Anomalies.save_outliers/3`
    # alone.
    field(:outlier_metrics, {:array, :string}, default: [])
    embeds_many(:outlier_metric_settings, OutlierMetric, on_replace: :delete)
    field(:outlier_metrics_version, :integer, default: 0)

    # The metrics anomalies watch in the product, empty until its members
    # choose their own (`NervesHub.Anomalies.metrics/1` gives the defaults
    # then), and the version every save moves on. Like `anomalies`, not one of
    # `@settings`: saving it ends anomalies and queues new ranges, so it
    # changes through `NervesHub.Anomalies.save_metrics/3` alone.
    embeds_many(:anomaly_metrics, Metric, on_replace: :delete)
    field(:anomaly_metrics_version, :integer, default: 0)

    # How the product's devices are judged for flapping connections. Empty
    # until its members change it, which reads as the defaults, so flapping
    # is on for every product. Changes through
    # `NervesHub.HealthDetections.save_flapping/3` alone, which ends the open
    # detections when it's turned off.
    embeds_one(:flapping, FlappingSettings, on_replace: :update, defaults_to_struct: true)

    # How the product's devices are judged for failing updates. Empty until
    # its members change it, which reads as the defaults, so it's on for
    # every product. Changes through
    # `NervesHub.HealthDetections.save_update_failures/3` alone, which ends
    # the open detections when it's turned off.
    embeds_one(:update_failures, UpdateFailureSettings, on_replace: :update, defaults_to_struct: true)

    # What each kind of detection counts as toward a device's health status.
    # Empty until its members change it, which reads as the defaults. Changes
    # through `NervesHub.HealthDetections.save_health_status/3` alone, which
    # works out again the status of every device it could change.
    embeds_one(:health_status, HealthStatusSettings, on_replace: :update, defaults_to_struct: true)

    # How the product's devices' alarms are kept as detections, and what each
    # counts as. Empty until its members change it, which reads as the
    # defaults. Changes through `NervesHub.HealthDetections.save_alarms/3`
    # alone, which works out again the status of every device a rule change
    # could change.
    embeds_one(:alarms, AlarmSettings, on_replace: :update, defaults_to_struct: true)

    embeds_one(:extensions, ProductExtensionsSetting, on_replace: :update)

    field(:device_count, :integer, virtual: true)

    field(:connected_devices_count, :integer, virtual: true, default: 0)
    field(:disconnected_devices_count, :integer, virtual: true, default: 0)

    timestamps()
  end

  def change_user_role(struct, params) do
    cast(struct, params, ~w(role)a)
    |> validate_required(~w(role)a)
  end

  @doc false
  def changeset(product, params) do
    product
    |> cast(params, @required_params ++ @settings)
    |> validate()
  end

  @doc """
  A new product in `org`. The org comes from `org`, never from `params`.
  """
  @spec create_changeset(Org.t(), map()) :: Ecto.Changeset.t()
  def create_changeset(%Org{} = org, params) do
    %__MODULE__{org_id: org.id}
    |> cast(params, [:name | @settings])
    |> validate()
  end

  @doc """
  Changes how the product's devices are judged for flapping connections,
  from `attrs` as `FlappingSettings.changeset/2` takes them.
  """
  @spec flapping_changeset(t(), map()) :: Ecto.Changeset.t()
  def flapping_changeset(%__MODULE__{} = product, attrs) when is_map(attrs) do
    product
    |> cast(%{flapping: attrs}, [])
    |> cast_embed(:flapping, with: &FlappingSettings.changeset/2, required: true)
  end

  @doc """
  Changes how the product's devices are judged for failing updates, from
  `attrs` as `UpdateFailureSettings.changeset/2` takes them.
  """
  @spec update_failures_changeset(t(), map()) :: Ecto.Changeset.t()
  def update_failures_changeset(%__MODULE__{} = product, attrs) when is_map(attrs) do
    product
    |> cast(%{update_failures: attrs}, [])
    |> cast_embed(:update_failures, with: &UpdateFailureSettings.changeset/2, required: true)
  end

  @doc """
  Changes what each kind of detection counts as toward the health status of
  the product's devices, from `attrs` as `HealthStatusSettings.changeset/2`
  takes them.
  """
  @spec health_status_changeset(t(), map()) :: Ecto.Changeset.t()
  def health_status_changeset(%__MODULE__{} = product, attrs) when is_map(attrs) do
    product
    |> cast(%{health_status: attrs}, [])
    |> cast_embed(:health_status, with: &HealthStatusSettings.changeset/2, required: true)
  end

  @doc """
  Changes how the product's devices' alarms are kept as detections and what
  each counts as, from `attrs` as `AlarmSettings.changeset/2` takes them.
  """
  @spec alarms_changeset(t(), map()) :: Ecto.Changeset.t()
  def alarms_changeset(%__MODULE__{} = product, attrs) when is_map(attrs) do
    product
    |> cast(%{alarms: attrs}, [])
    |> cast_embed(:alarms, with: &AlarmSettings.changeset/2, required: true)
  end

  @doc """
  Sets whether the product's devices are judged for anomalies.

  Who may set which mode is `NervesHub.Anomalies`' to decide.
  """
  @spec anomalies_changeset(t(), :off | :preview | :on) :: Ecto.Changeset.t()
  def anomalies_changeset(%__MODULE__{} = product, mode) when mode in [:off, :preview, :on] do
    change(product, anomalies: mode)
  end

  @max_anomaly_metrics 7

  @doc "The most metrics anomalies can watch in a product."
  @spec max_anomaly_metrics() :: 7
  def max_anomaly_metrics(), do: @max_anomaly_metrics

  @doc """
  Checks a list of metrics for anomalies to watch, each a map of
  `NervesHub.Anomalies.Metric` fields: at least one and at most
  `max_anomaly_metrics/0`, each metric once.

  Only checks: `NervesHub.Anomalies.save_metrics/3` decides what's stored.
  """
  @spec anomaly_metrics_changeset(t(), [map()]) :: Ecto.Changeset.t()
  def anomaly_metrics_changeset(%__MODULE__{} = product, metrics) when is_list(metrics) do
    product
    |> cast(%{anomaly_metrics: metrics}, [])
    |> cast_embed(:anomaly_metrics, with: &Metric.changeset/2)
    |> validate_anomaly_metrics()
  end

  defp validate_anomaly_metrics(changeset) do
    metrics = get_field(changeset, :anomaly_metrics)
    keys = Enum.map(metrics, & &1.key)

    cond do
      metrics == [] ->
        add_error(changeset, :anomaly_metrics, "should have at least one metric")

      length(metrics) > @max_anomaly_metrics ->
        add_error(changeset, :anomaly_metrics, "should have at most %{count} metrics", count: @max_anomaly_metrics)

      length(Enum.uniq(keys)) < length(keys) ->
        add_error(changeset, :anomaly_metrics, "has a metric more than once")

      true ->
        changeset
    end
  end

  @doc """
  Puts the metrics anomalies watch, already checked, and moves the version
  on. An empty list means the defaults.
  """
  @spec put_anomaly_metrics_changeset(t(), [Metric.t()]) :: Ecto.Changeset.t()
  def put_anomaly_metrics_changeset(%__MODULE__{} = product, metrics) when is_list(metrics) do
    product
    |> change(anomaly_metrics_version: product.anomaly_metrics_version + 1)
    |> put_embed(:anomaly_metrics, metrics)
  end

  @doc """
  Changes whether the product's devices are compared with their peers, on
  which metrics and how, and moves the version on.

  `metrics` are as `NervesHub.Insights.Outliers.check_metrics/1` takes them,
  already checked one by one. Equal to the defaults, nothing is stored, so
  the product follows the defaults if they change.
  """
  @spec outliers_changeset(t(), boolean(), [OutlierMetric.t()]) :: Ecto.Changeset.t()
  def outliers_changeset(%__MODULE__{} = product, enabled, metrics) when is_boolean(enabled) and is_list(metrics) do
    stored = Outliers.stored_metrics(metrics)

    changeset =
      product
      |> change(
        outliers_enabled: enabled,
        outlier_metrics: Enum.map(stored, & &1.key),
        outlier_metrics_version: product.outlier_metrics_version + 1
      )
      |> put_embed(:outlier_metric_settings, stored)

    case Outliers.check_metrics(metrics) do
      :ok -> changeset
      {:error, message} -> add_error(changeset, :outlier_metrics, message)
    end
  end

  defp validate(changeset) do
    changeset
    |> cast_embed(:extensions)
    |> update_change(:name, &trim/1)
    |> validate_required(@required_params)
    |> validate_allowed_update_tools()
    |> validate_required([:device_file_days_to_keep])
    |> validate_number(:device_file_days_to_keep, greater_than_or_equal_to: 1, less_than_or_equal_to: 3650)
    |> unique_constraint(:name, name: :products_org_id_name_index)
  end

  @doc """
  Whether this product accepts firmware handled by `tool`.
  """
  @spec accepts_update_tool?(t(), String.t()) :: boolean()
  def accepts_update_tool?(%__MODULE__{allowed_update_tools: tools}, tool) do
    tool in (tools || ["fwup"])
  end

  # A tool must exist, and must be enabled for this instance — a product listing
  # a format the instance will not recognise is a setting that reads as on and
  # behaves as off.
  #
  # `validate_change/3` only fires when the field is being changed, so an
  # instance that turns a format off does not invalidate the products that had
  # already opted into it.
  defp validate_allowed_update_tools(changeset) do
    known = Map.keys(UpdateTool.known())
    enabled = Map.keys(UpdateTool.all())

    validate_change(changeset, :allowed_update_tools, fn :allowed_update_tools, tools ->
      unknown = Enum.reject(tools, &(&1 in known))
      disabled = Enum.filter(tools, &(&1 in known and &1 not in enabled))

      cond do
        unknown != [] ->
          [allowed_update_tools: "unknown update tool(s): #{Enum.join(unknown, ", ")}"]

        disabled != [] ->
          [
            allowed_update_tools:
              "not enabled on #{NervesHub.Branding.friendly_platform_name()}: #{Enum.join(disabled, ", ")}"
          ]

        true ->
          []
      end
    end)
  end

  def delete_changeset(product, _params \\ %{}) do
    deleted_at = DateTime.truncate(DateTime.utc_now(), :second)

    product
    |> change()
    |> put_change(:deleted_at, deleted_at)
  end

  defp trim(string) when is_binary(string) do
    string
    |> String.split(" ", trim: true)
    |> Enum.join(" ")
  end

  defp trim(string), do: string
end

defmodule NervesHub.ManagedDeployments.DeploymentWorkflowStep do
  use Ecto.Schema

  import Ecto.Changeset

  alias NervesHub.Accounts.User
  alias NervesHub.Devices.Device
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.Types.Tag

  @type t :: %__MODULE__{}

  schema "deployment_workflow_steps" do
    belongs_to(:deployment_release, DeploymentRelease)

    many_to_many :devices, Device, join_through: "deployment_workflow_steps_devices"

    belongs_to(:skipped_by, User)
    belongs_to(:approved_by, User)

    field(:number, :integer)

    field(:name, :string)
    field(:description, :string)

    field(:type, Ecto.Enum,
      values: [:update_devices, :approval_required, :monitor, :catch_all],
      default: :update_devices
    )

    field(:status, Ecto.Enum, values: [:waiting, :in_progress, :completed, :skipped, :error], default: :waiting)

    # Network interfaces are the humanised names the rest of the system stores
    # (see `Devices.DeviceConnection.humanized_network_interface_name/1`), not the
    # raw `wlan0`/`eth0` a device reports. Kept identical to a deployment group's
    # `release_network_interfaces` so a step filters the same way a release does.
    embeds_one :matching_conditions, __MODULE__.Conditions, primary_key: false, on_replace: :update do
      field(:tags, Tag, default: [])

      field(:network_interfaces, {:array, Ecto.Enum},
        values: [:wifi, :ethernet, :cellular, :unknown],
        default: []
      )

      # How many devices the step covers at most: a number, or nil for every
      # device it matches. A definition that gives conditions without either
      # limit gets 10.
      field(:match_limit, :integer, default: 10)

      # A share of the devices the step matches, from 1 to 100, which
      # `Workflows.start_step/2` works out into `match_limit` as the step
      # starts. Until then `match_limit` keeps its default, so a node on an
      # earlier release that starts the step covers 10 devices rather than
      # every one.
      field(:match_percent, :integer)
    end

    field(:concurrency, :integer, default: 10)

    # How many of the step's devices may fail before the step itself is failed.
    # Exactly one of the two is set; nil means the step never fails on device
    # failures, which is what a catch_all wants — it is the release's steady
    # state and there is nothing after it to hold back.
    embeds_one :failure_tolerance, __MODULE__.FailureTolerance, primary_key: false, on_replace: :update do
      field(:devices, :integer)
      field(:percent, :integer)
    end

    # What a `monitor` step watches, for how long, and what counts as getting
    # worse. A monitor step updates nothing: it holds the workflow while the
    # devices earlier steps updated show whether the release suits them, and
    # stops it when `failure_tolerance` of them get worse (see
    # `NervesHub.ManagedDeployments.Monitor`). Nil on every other type.
    #
    #   * `duration_minutes` - how long it watches, from when it starts
    #   * `watch` - `:all_updated`, every device the release's earlier steps
    #     updated, or `:previous_step`, only the last update step's
    #   * `level` - the health status that counts, `:unhealthy` or, stricter,
    #     `:warning` (which counts Unhealthy too)
    #   * `compare_to_before` - whether a device counts only when it's worse
    #     than it was before its update, so one that was already Unhealthy
    #     and stayed that way doesn't
    embeds_one :monitor, __MODULE__.Monitor, primary_key: false, on_replace: :update do
      field(:duration_minutes, :integer)
      field(:watch, Ecto.Enum, values: [:all_updated, :previous_step], default: :all_updated)
      field(:level, Ecto.Enum, values: [:unhealthy, :warning], default: :unhealthy)
      field(:compare_to_before, :boolean, default: true)
    end

    field(:approved_at, :naive_datetime)
    field(:started_at, :naive_datetime)
    field(:skipped_at, :naive_datetime)
    field(:finished_at, :naive_datetime)
  end

  @doc """
  What to call a step on screen.

  A name is required of an uploaded definition, but not every step comes from
  one: the trailing catch_all is generated, and steps stored before names were
  required still have none. Falling back on the type keeps those readable.
  """
  @spec label(t()) :: String.t()
  def label(%__MODULE__{name: name}) when is_binary(name) and name != "", do: name
  def label(%__MODULE__{type: :approval_required}), do: "Approval required"
  def label(%__MODULE__{type: :catch_all}), do: "Remaining devices"
  def label(%__MODULE__{type: :monitor}), do: "Monitor"
  def label(%__MODULE__{number: number}), do: "Step #{number}"

  def new_catch_all(number) do
    change(%__MODULE__{}, %{type: :catch_all, number: number})
  end

  # A catch_all covers whatever earlier steps left, so it has no conditions of
  # its own to carry across.
  def new_changeset(%{"type" => "catch_all"} = step_definition, number) do
    %__MODULE__{}
    |> change()
    |> put_change(:type, :catch_all)
    |> maybe_put_change(:name, step_definition["name"])
    |> maybe_put_change(:description, step_definition["description"])
    |> maybe_put_change(:concurrency, step_definition["concurrent_updates"])
    |> put_change(:number, number)
  end

  # An approval step covers no devices at all — it only holds the workflow until
  # somebody says to carry on.
  def new_changeset(%{"type" => "approval_required"} = step_definition, number) do
    %__MODULE__{}
    |> change()
    |> put_change(:type, :approval_required)
    |> maybe_put_change(:name, step_definition["name"])
    |> maybe_put_change(:description, step_definition["description"])
    |> put_change(:number, number)
  end

  # A monitor step watches devices other steps updated, so it has no
  # conditions or concurrency of its own. Its tolerance is how many of those
  # devices may get worse, one unless it says otherwise.
  def new_changeset(%{"type" => "monitor"} = step_definition, number) do
    %__MODULE__{}
    |> change()
    |> put_change(:type, :monitor)
    |> maybe_put_change(:name, step_definition["name"])
    |> maybe_put_change(:description, step_definition["description"])
    |> put_embed(:monitor, monitor(step_definition))
    |> put_embed(:failure_tolerance, failure_tolerance(step_definition["failure_tolerance"]))
    |> put_change(:number, number)
  end

  def new_changeset(step_definition, number) do
    %__MODULE__{}
    |> change()
    |> maybe_put_change(:name, step_definition["name"])
    |> maybe_put_change(:description, step_definition["description"])
    |> maybe_put_change(:type, step_type(step_definition["type"]))
    |> maybe_put_change(:concurrency, step_definition["concurrent_updates"])
    |> maybe_put_embed(:matching_conditions, matching_conditions(step_definition["matching_conditions"]))
    |> put_embed(:failure_tolerance, failure_tolerance(step_definition["failure_tolerance"]))
    |> put_change(:number, number)
  end

  defp maybe_put_change(changeset, _field, nil), do: changeset

  defp maybe_put_change(changeset, field, value) do
    put_change(changeset, field, value)
  end

  defp maybe_put_embed(changeset, _field, nil), do: changeset

  defp maybe_put_embed(changeset, field, value) do
    put_embed(changeset, field, value)
  end

  # Definitions are uploaded by users, so the strings are mapped rather than
  # converted — `String.to_atom/1` on uploaded content grows the atom table.
  # An unrecognised type is left unset for the changeset to reject.
  defp step_type("update_devices"), do: :update_devices
  defp step_type("approval_required"), do: :approval_required
  defp step_type("monitor"), do: :monitor
  defp step_type("catch_all"), do: :catch_all
  defp step_type(_other), do: nil

  # A step that updates devices is meant to stop the rollout when they fail, so
  # the useful default is the strictest one. Saying nothing gets you a step that
  # halts on the first device it cannot update.
  @default_failure_tolerance %{devices: 1}

  defp failure_tolerance(nil), do: cast_failure_tolerance(@default_failure_tolerance)

  defp failure_tolerance(tolerance) when is_map(tolerance) do
    cast_failure_tolerance(Map.take(tolerance, ["devices", "percent"]))
  end

  defp failure_tolerance(_other), do: cast_failure_tolerance(@default_failure_tolerance)

  defp cast_failure_tolerance(params) do
    cast(%__MODULE__.FailureTolerance{}, params, [:devices, :percent])
  end

  # `WorkflowValidator` requires `duration_minutes` of a monitor step and the
  # schema checks each field's type and values, so casting here only turns the
  # strings into the enums. Cast rather than put, as `matching_conditions/1` is,
  # so anything the schema let through that the fields can't hold fails the changeset.
  defp monitor(definition) do
    cast(
      %__MODULE__.Monitor{},
      Map.take(definition, ["duration_minutes", "watch", "level", "compare_to_before"]),
      [:duration_minutes, :watch, :level, :compare_to_before]
    )
    |> validate_required([:duration_minutes])
    |> validate_number(:duration_minutes, greater_than: 0)
  end

  defp matching_conditions(nil), do: nil

  # Cast rather than put the raw map: an unrecognised network interface has to
  # fail here, where it becomes a changeset error the upload can report. Written
  # through unchecked it would dump fine and then raise on every read of the
  # step, including inside the orchestrator.
  defp matching_conditions(conditions) when is_map(conditions) do
    cast(
      %__MODULE__.Conditions{},
      Map.take(conditions, ["tags", "network_interfaces", "match_limit", "match_percent"]),
      [:tags, :network_interfaces, :match_limit, :match_percent]
    )
  end

  defp matching_conditions(_other), do: nil
end

defmodule NervesHub.ScriptRunners.ScriptRunner do
  @moduledoc """
  One bulk script execution: a script body, the filter that chose its devices,
  and how far it got.

  The row is history. `text` is a snapshot of the code taken when the run was
  created, so a run still shows what ran after the script it was copied from is
  edited or deleted — which is why there is no changeset here that writes `text`
  a second time, and no `update/2` in `NervesHub.ScriptRunners`. The changesets
  below otherwise only move the run through its statuses.

  `description` is the one exception: it is the operator's commentary on the run
  rather than a record of what the run did, so it stays editable afterwards
  through `description_changeset/2`.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias NervesHub.Accounts.User
  alias NervesHub.Products.Product
  alias NervesHub.ScriptRunners.ScriptRunnerDevice
  alias NervesHub.Scripts.Script
  alias NervesHub.Types.Tag

  @type t :: %__MODULE__{}

  @typedoc """
  How the devices for a run were chosen: device tags, a pasted list of device
  identifiers, or membership of one or more deployment groups.
  """
  @type filter_type :: :tags | :identifiers | :deployment_groups

  @typedoc """
  A run is `:pending` until its first devices are dispatched, `:running` while
  they are being worked through, and `:completed` when every device reached a
  terminal status.
  """
  @type status :: :pending | :running | :completed

  @filter_types [:tags, :identifiers, :deployment_groups]
  @statuses [:pending, :running, :completed]
  @tag_operators [:and, :or]
  @max_text_bytes 65_536

  schema "script_runners" do
    belongs_to(:product, Product)
    belongs_to(:created_by, User, where: [deleted_at: nil])

    # The run this one is a rerun of, or `nil` for a run started from the form.
    # Also `nil` once the original is deleted. Only `rerun_of_changeset/2` sets
    # it, so a form submission cannot point a run at another product's.
    belongs_to(:rerun_of, __MODULE__)

    has_many(:script_runner_devices, ScriptRunnerDevice)

    # What the listing shows. `text` is ad-hoc and often long, so it makes a poor
    # label for the one column a person scans; the name is what the operator
    # calls this run.
    field(:name, :string)

    # Operator commentary: why this was run, what to make of what came back. The
    # one field on a run that stays editable after it is created -- see
    # `description_changeset/2` and the moduledoc.
    field(:description, :string)

    field(:text, :string)
    field(:language, Ecto.Enum, values: Script.languages(), default: :elixir)

    field(:filter_type, Ecto.Enum, values: @filter_types)

    # The values the chosen `filter_type` needs. Every type's fields live here
    # rather than in three columns that are null two thirds of the time; which
    # ones matter is decided by `filter_type`, and validated as such below.
    embeds_one :filter, __MODULE__.Filter, primary_key: false, on_replace: :update do
      field(:tags, Tag, default: [])

      # Matches `DeploymentGroup.Conditions`:
      #   :and - a device must carry all of the tags
      #   :or  - a device must carry at least one of them
      #
      # No default, deliberately: the two select different fleets from the same
      # tags, so guessing on the operator's behalf means running an operator's
      # script somewhere they did not choose. Required whenever `filter_type` is
      # `:tags` -- see `validate_filter_for_type/1`.
      field(:tag_operator, Ecto.Enum, values: [:and, :or])

      field(:identifiers, {:array, :string}, default: [])
      field(:deployment_group_ids, {:array, :id}, default: [])
    end

    field(:status, Ecto.Enum, values: @statuses, default: :pending)

    field(:device_count, :integer, default: 0)
    field(:started_at, :utc_datetime_usec)
    field(:finished_at, :utc_datetime_usec)

    timestamps()
  end

  @doc """
  The filter types a run can target its devices with.
  """
  @spec filter_types() :: [filter_type(), ...]
  def filter_types(), do: @filter_types

  @doc """
  A human readable name for a filter type.
  """
  @spec filter_type_label(filter_type()) :: String.t()
  def filter_type_label(:tags), do: "Tags"
  def filter_type_label(:identifiers), do: "Device identifiers"
  def filter_type_label(:deployment_groups), do: "Deployment groups"

  @doc """
  The ways multiple tags can be combined.

  For the UI to offer: there is no default, so one of these has to be chosen
  whenever a run filters by tags.
  """
  @spec tag_operators() :: [:and | :or, ...]
  def tag_operators(), do: @tag_operators

  @doc """
  A human readable name for a tag operator.

  Says which devices match rather than naming the operator: "Require all" read
  as "these tags and no others" as easily as "at least these tags", and only the
  second is what `:and` does.
  """
  @spec tag_operator_label(:and | :or) :: String.t()
  def tag_operator_label(:and), do: "Devices with every tag"
  def tag_operator_label(:or), do: "Devices with any tag"

  @doc """
  What a tag operator selects, in a sentence, for the form to explain each choice
  with.
  """
  @spec tag_operator_description(:and | :or) :: String.t()
  def tag_operator_description(:and), do: "A device needs every tag listed. Other tags on the device don't matter."
  def tag_operator_description(:or), do: "A device needs at least one of the tags listed."

  @doc """
  Build a run for a product.

  The only changeset that writes `text`, and the reason the module has no update
  path: see the moduledoc.
  """
  @spec create_changeset(Product.t(), User.t(), map()) :: Ecto.Changeset.t()
  def create_changeset(product, created_by, params) do
    %__MODULE__{}
    |> cast(params, [:name, :description, :text, :language, :filter_type, :device_count])
    # The description is required so a run says why it was started. A run is
    # history, and "Reboot fleet" alone rarely explains itself a month later.
    |> validate_required([:name, :description, :text, :filter_type])
    |> validate_length(:name, max: 255)
    # Far more than a diagnostic script needs. The text is pushed to every device
    # the run targets, so an unbounded one is that much traffic per device.
    |> validate_length(:text, max: @max_text_bytes, count: :bytes)
    |> cast_embed(:filter, required: true, with: &filter_changeset/2)
    |> validate_filter_for_type()
    |> put_assoc(:product, product)
    |> foreign_key_constraint(:product_id)
    |> put_assoc(:created_by, created_by)
    |> foreign_key_constraint(:created_by_id)
    |> unique_name_constraint()
  end

  @doc """
  Record that the run being built is a rerun of `original`.

  Applied to a `create_changeset/3` by `NervesHub.ScriptRunners.rerun/3`, and
  kept out of that changeset's `cast` so that no params can set it.
  """
  @spec rerun_of_changeset(Ecto.Changeset.t(), t()) :: Ecto.Changeset.t()
  def rerun_of_changeset(changeset, %__MODULE__{id: original_id}) do
    changeset
    |> put_change(:rerun_of_id, original_id)
    |> foreign_key_constraint(:rerun_of_id)
  end

  @doc """
  Update a run's description.

  The only changeset an operator can write to a run through after it exists, and
  deliberately narrow: everything else about a run is a record of what happened.
  The status changesets below are written by the dispatcher, not by people. See
  the moduledoc.
  """
  @spec description_changeset(t(), map()) :: Ecto.Changeset.t()
  def description_changeset(%__MODULE__{} = runner, params) do
    runner
    |> cast(params, [:description])
    |> validate_required([:description])
  end

  @doc """
  Hang a duplicate-name error on `:name` rather than on the index.

  Exposed because a rerun builds its own name and needs the same error shape when
  it loses a race for it.
  """
  @spec unique_name_constraint(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  def unique_name_constraint(changeset) do
    unique_constraint(changeset, :name,
      name: :script_runners_product_id_name_index,
      message: "has already been used by another run in this product"
    )
  end

  @doc """
  Record that a run's devices have started being worked through.
  """
  @spec running_changeset(t()) :: Ecto.Changeset.t()
  def running_changeset(%__MODULE__{} = runner) do
    runner
    |> cast(%{status: :running, started_at: DateTime.utc_now()}, [:status, :started_at])
    |> validate_required([:status, :started_at])
  end

  @doc """
  Every device reached a terminal status.
  """
  @spec finished_changeset(t()) :: Ecto.Changeset.t()
  def finished_changeset(%__MODULE__{} = runner) do
    runner
    |> cast(%{status: :completed, finished_at: DateTime.utc_now()}, [:status, :finished_at])
    |> validate_required([:status, :finished_at])
  end

  @doc """
  Split pasted device identifiers into a list.

  Accepts what a person pastes: commas, newlines, surrounding whitespace, blank
  entries and repeats.
  """
  @spec parse_identifiers(String.t() | [String.t()] | nil) :: [String.t()]
  def parse_identifiers(nil), do: []

  def parse_identifiers(identifiers) when is_list(identifiers) do
    identifiers
    |> Enum.join(",")
    |> parse_identifiers()
  end

  def parse_identifiers(identifiers) when is_binary(identifiers) do
    identifiers
    |> String.split([",", "\n", "\r"])
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  # The filter's own fields are always cast; which of them are required is a
  # question about `filter_type`, so it is asked on the outer changeset where
  # that field can be read.
  #
  # Identifiers arrive as a pasted blob as often as a list, so they are split
  # before casting -- storing them parsed means every reader gets the same list
  # rather than re-splitting the raw paste.
  defp filter_changeset(filter, params) do
    params = normalise_identifiers(params)

    cast(filter, params, [:tags, :tag_operator, :identifiers, :deployment_group_ids])
  end

  defp normalise_identifiers(params) do
    cond do
      Map.has_key?(params, :identifiers) ->
        Map.put(params, :identifiers, parse_identifiers(params[:identifiers]))

      Map.has_key?(params, "identifiers") ->
        Map.put(params, "identifiers", parse_identifiers(params["identifiers"]))

      true ->
        params
    end
  end

  defp validate_filter_for_type(changeset) do
    case get_field(changeset, :filter_type) do
      :tags ->
        changeset
        |> validate_filter_present(:tags, "at least one tag is required")
        |> validate_tag_operator_chosen()

      :identifiers ->
        validate_filter_present(changeset, :identifiers, "at least one device identifier is required")

      :deployment_groups ->
        validate_filter_present(changeset, :deployment_group_ids, "at least one deployment group is required")

      nil ->
        changeset
    end
  end

  defp validate_filter_present(changeset, field, message) do
    case get_field(changeset, :filter) do
      %{^field => [_ | _]} -> changeset
      _empty -> add_error(changeset, :filter, message)
    end
  end

  # "All of these tags" and "any of these tags" select different fleets from the
  # same list, so which was meant is the operator's to say rather than ours to
  # assume.
  defp validate_tag_operator_chosen(changeset) do
    case get_field(changeset, :filter) do
      %{tag_operator: operator} when operator in [:and, :or] ->
        changeset

      _unchosen ->
        add_error(changeset, :filter, "choose whether devices need every tag or any tag")
    end
  end
end

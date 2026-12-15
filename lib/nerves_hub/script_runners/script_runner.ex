defmodule NervesHub.ScriptRunners.ScriptRunner do
  @moduledoc """
  One bulk script run: the script, the filter that chose its devices, and its
  status.

  A run is history. `text` is a snapshot written once by `create_changeset/3`.
  Only `description` can be edited afterwards (`description_changeset/2`).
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
  How a run chose its devices.
  """
  @type filter_type :: :tags | :identifiers | :deployment_groups

  @typedoc """
  `:pending` until first dispatched, `:running` while devices are worked through,
  `:completed` once every device has a terminal status.
  """
  @type status :: :pending | :running | :completed

  @filter_types [:tags, :identifiers, :deployment_groups]
  @statuses [:pending, :running, :completed]
  @tag_operators [:and, :or]
  @max_text_bytes 65_536
  # The list is stored on the run and loaded with it; bigger fleets use tags or
  # deployment groups.
  @max_identifiers 20_000
  @max_description_length 4_000

  schema "script_runners" do
    belongs_to(:product, Product)
    belongs_to(:created_by, User, where: [deleted_at: nil])

    # `nil` unless a rerun, or once the original is deleted. Set only by
    # `rerun_of_changeset/2`, never from params.
    belongs_to(:rerun_of, __MODULE__)

    has_many(:script_runner_devices, ScriptRunnerDevice)

    field(:name, :string)

    # Why the run was started. The only field editable afterwards.
    field(:description, :string)

    field(:text, :string)
    field(:language, Ecto.Enum, values: Script.languages(), default: :elixir)

    field(:filter_type, Ecto.Enum, values: @filter_types)

    # Fields for every filter type; `filter_type` decides which are required.
    embeds_one :filter, __MODULE__.Filter, primary_key: false, on_replace: :update do
      field(:tags, Tag, default: [])

      # `:and` -- every tag; `:or` -- at least one. No default: the two select
      # different fleets, so the operator must choose.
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
  The tag operators a run can use. There is no default.
  """
  @spec tag_operators() :: [:and | :or, ...]
  def tag_operators(), do: @tag_operators

  @doc """
  A tag operator's label, naming which devices match.
  """
  @spec tag_operator_label(:and | :or) :: String.t()
  def tag_operator_label(:and), do: "Devices with every tag"
  def tag_operator_label(:or), do: "Devices with any tag"

  @doc """
  A sentence explaining a tag operator, for the form.
  """
  @spec tag_operator_description(:and | :or) :: String.t()
  def tag_operator_description(:and), do: "A device needs every tag listed. Other tags on the device don't matter."
  def tag_operator_description(:or), do: "A device needs at least one of the tags listed."

  @doc """
  Build a new run for a product. The only changeset that writes `text`.
  """
  @spec create_changeset(Product.t(), User.t(), map()) :: Ecto.Changeset.t()
  def create_changeset(product, created_by, params) do
    %__MODULE__{}
    |> cast(params, [:name, :description, :text, :language, :filter_type])
    # A run should say why it was started.
    |> validate_required([:name, :description, :text, :filter_type])
    |> validate_length(:name, max: 255)
    |> validate_length(:description, max: @max_description_length)
    # Sent to every targeted device, so it is capped.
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
  Mark a `create_changeset/3` as a rerun of `original`. Kept out of `cast` so
  params can't set it.
  """
  @spec rerun_of_changeset(Ecto.Changeset.t(), t()) :: Ecto.Changeset.t()
  def rerun_of_changeset(changeset, %__MODULE__{id: original_id}) do
    changeset
    |> put_change(:rerun_of_id, original_id)
    |> foreign_key_constraint(:rerun_of_id)
  end

  @doc """
  Change a run's description, the only field editable after creation.
  """
  @spec description_changeset(t(), map()) :: Ecto.Changeset.t()
  def description_changeset(%__MODULE__{} = runner, params) do
    runner
    |> cast(params, [:description])
    |> validate_required([:description])
    |> validate_length(:description, max: @max_description_length)
  end

  @doc """
  Report a duplicate name as an error on `:name`.
  """
  @spec unique_name_constraint(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  def unique_name_constraint(changeset) do
    unique_constraint(changeset, :name,
      name: :script_runners_product_id_name_index,
      message: "has already been used by another run in this product"
    )
  end

  @doc """
  Mark a run `:running`.
  """
  @spec running_changeset(t()) :: Ecto.Changeset.t()
  def running_changeset(%__MODULE__{} = runner) do
    runner
    |> cast(%{status: :running, started_at: DateTime.utc_now()}, [:status, :started_at])
    |> validate_required([:status, :started_at])
  end

  @doc """
  Mark a run `:completed`.
  """
  @spec finished_changeset(t()) :: Ecto.Changeset.t()
  def finished_changeset(%__MODULE__{} = runner) do
    runner
    |> cast(%{status: :completed, finished_at: DateTime.utc_now()}, [:status, :finished_at])
    |> validate_required([:status, :finished_at])
  end

  @doc """
  Every field except `filter` and `text`, for listing runs cheaply. An
  identifiers filter can hold #{@max_identifiers} identifiers.
  """
  @spec listing_fields() :: [atom(), ...]
  def listing_fields(), do: __schema__(:fields) -- [:filter, :text]

  @doc """
  The longest a run's description may be, in characters.
  """
  @spec max_description_length() :: 4_000
  def max_description_length(), do: @max_description_length

  @doc """
  The most device identifiers one run's list may hold.
  """
  @spec max_identifiers() :: 20_000
  def max_identifiers(), do: @max_identifiers

  @doc """
  Split pasted identifiers on commas and newlines, trimming them and dropping
  blanks and repeats.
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

  # Which fields are required depends on `filter_type`, so that is validated on
  # the outer changeset. Identifiers are split here, so they are stored as a list.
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
        changeset
        |> validate_filter_present(:identifiers, "at least one device identifier is required")
        |> validate_identifier_count()

      :deployment_groups ->
        validate_filter_present(changeset, :deployment_group_ids, "at least one deployment group is required")

      nil ->
        changeset
    end
  end

  defp validate_identifier_count(changeset) do
    case get_field(changeset, :filter) do
      %{identifiers: identifiers} when length(identifiers) > @max_identifiers ->
        add_error(
          changeset,
          :filter,
          "at most #{@max_identifiers} device identifiers; use tags or deployment groups for more"
        )

      _within ->
        changeset
    end
  end

  defp validate_filter_present(changeset, field, message) do
    case get_field(changeset, :filter) do
      %{^field => [_ | _]} -> changeset
      _empty -> add_error(changeset, :filter, message)
    end
  end

  defp validate_tag_operator_chosen(changeset) do
    case get_field(changeset, :filter) do
      %{tag_operator: operator} when operator in [:and, :or] ->
        changeset

      _unchosen ->
        add_error(changeset, :filter, "choose whether devices need every tag or any tag")
    end
  end
end

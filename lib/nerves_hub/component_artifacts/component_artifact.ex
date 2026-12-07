defmodule NervesHub.ComponentArtifacts.ComponentArtifact do
  @moduledoc """
  What a product's components can be updated to: one version of one thing
  a component model holds, its `firmware` or another `versions` key such as a
  `keypad_config`.

  Every format but `image_reference` is a file NervesHub hosts. An
  `image_reference` is a container image the device pulls from its registry,
  pinned by digest, and has no file.

  `version` is what a component reports under `key` once it runs the
  artifact, compared exactly as written, and `label` what the web UI shows in
  its place (`1.0.6` for `0x00001006`, a tag for a digest). A container image
  can be reported by more than one digest, so `alternate_versions` are the
  others that count too (`versions/1`). `details` keeps what was read from
  the file or the registry: a Zigbee OTA file's header, a UF2 file's
  families and blocks, an image's platform or platforms.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias NervesHub.Accounts.User
  alias NervesHub.Products.Product

  @type t :: %__MODULE__{}

  @formats [:uf2, :zigbee_ota, :binary, :docker_archive, :image_reference]

  # A `versions` key is written as a namespace is.
  @key_pattern ~r/\A[a-z][a-z0-9_]{0,31}\z/

  @max_version_length 255
  @max_label_length 64
  @max_notes_length 1000
  @max_filename_length 255

  # The foreign key from a release's carried artifacts, which refuses deleting
  # an artifact a release carries.
  @in_release_constraint "deployment_release_component_artifacts_artifact_fkey"

  schema "component_artifacts" do
    belongs_to(:product, Product, where: [deleted_at: nil])
    belongs_to(:uploaded_by, User)

    field(:uuid, Ecto.UUID, autogenerate: true)

    field(:namespace, :string)
    field(:vendor, :string)
    field(:model, :string)
    field(:key, :string)

    field(:version, :string)
    field(:alternate_versions, {:array, :string}, default: [])
    field(:label, :string)
    field(:notes, :string)

    field(:format, Ecto.Enum, values: @formats)
    field(:details, :map, default: %{})

    field(:filename, :string)
    field(:size, :integer)
    field(:sha256, :string)
    field(:storage_key, :string)

    timestamps(type: :utc_datetime_usec)
  end

  @doc "How long a version may be: as long as a component may report one."
  @spec max_version_length() :: 255
  def max_version_length(), do: @max_version_length

  @doc "How long a label may be."
  @spec max_label_length() :: 64
  def max_label_length(), do: @max_label_length

  @doc """
  An image's tag as the label to suggest for it, or `nil` when it's too long
  to be one: a tag can run to 128 characters.
  """
  @spec label_from_tag(String.t() | nil) :: String.t() | nil
  def label_from_tag(tag) when is_binary(tag) do
    if String.length(tag) <= @max_label_length, do: tag
  end

  def label_from_tag(nil), do: nil

  @doc "How long notes may be."
  @spec max_notes_length() :: 1000
  def max_notes_length(), do: @max_notes_length

  @doc "How long a stored file name may be."
  @spec max_filename_length() :: 255
  def max_filename_length(), do: @max_filename_length

  @doc """
  A changeset for what a person chooses about an upload: the `versions` key,
  the version, a label and notes.

  The model, the file and what was read from it are put on the struct by
  `NervesHub.ComponentArtifacts`, never taken from params. A label or notes
  sent blank are left out, and a version is trimmed, since a stray space
  would make it a version no component reports. None of them may hold a NUL
  character, which Postgres won't store.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = artifact, params) do
    artifact
    |> cast(params, [:key, :version, :label, :notes])
    |> update_change(:version, &String.trim/1)
    |> update_change(:label, &String.trim/1)
    |> validate_required([:key, :version], message: "can't be blank")
    |> validate_format(:key, @key_pattern, message: "isn't a key a component reports")
    |> validate_length(:version, max: @max_version_length, count: :codepoints)
    |> validate_length(:label, max: @max_label_length, count: :codepoints)
    |> validate_length(:notes, max: @max_notes_length, count: :codepoints)
    |> validate_no_nul([:version, :label, :notes])
    |> unique_constraint([:product_id, :namespace, :vendor, :model, :key, :version],
      name: :component_artifacts_model_key_version_index,
      error_key: :version,
      message: if(image?(artifact), do: "is already added", else: "is already uploaded")
    )
  end

  defp validate_no_nul(changeset, fields) do
    Enum.reduce(fields, changeset, fn field, changeset ->
      validate_change(changeset, field, fn ^field, value ->
        if String.contains?(value, <<0>>), do: [{field, "can't contain a NUL character"}], else: []
      end)
    end)
  end

  @doc """
  Every version a component may report under the artifact's `key` that
  counts as running it: `version` first, then `alternate_versions`.
  """
  @spec versions(t()) :: [String.t()]
  def versions(%__MODULE__{version: version, alternate_versions: alternates}), do: [version | alternates || []]

  @doc "Whether the artifact is a container image, from its registry or an archive."
  @spec image?(t()) :: boolean()
  def image?(%__MODULE__{format: format}), do: format in [:docker_archive, :image_reference]

  @doc """
  A changeset for deleting `artifact`, refused while a deployment release
  carries it.
  """
  @spec delete_changeset(t()) :: Ecto.Changeset.t()
  def delete_changeset(%__MODULE__{} = artifact) do
    artifact
    |> change()
    |> foreign_key_constraint(:id, name: @in_release_constraint, message: "is in a release")
  end

  @doc "The constraint that refuses deleting an artifact a release carries."
  @spec in_release_constraint() :: String.t()
  def in_release_constraint(), do: @in_release_constraint

  @doc "What the web UI calls the version: its label when it has one."
  @spec display_version(t()) :: String.t()
  def display_version(%__MODULE__{label: label}) when is_binary(label) and label != "", do: label
  def display_version(%__MODULE__{version: version}), do: version
end

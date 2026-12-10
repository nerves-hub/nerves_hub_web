defmodule NervesHub.ComponentArtifacts do
  @moduledoc """
  What a product's components can be updated to (`ComponentArtifact`), one
  version of one model's `versions` key at a time.

  Uploading is two steps: `inspect_file/2` reads the file as soon as it's
  picked, so the caller can show what's in it and suggest a version, then
  `create/6` stores it once the key and version are chosen. `check_model/2`
  says whether a file can be for a model before anything is stored, and
  `create/6` checks it again.

  A container model's versions are images (docs/containers.md): an archive
  uploaded as a file (`docker_archive`), or an image added with
  `add_image/5` (`image_reference`), either looked up once in its registry
  with `look_up_image/4` or, for a private image, read from its index with
  `image_from_index/4`. Neither has its key or version picked by hand: an
  archive updates `image_id` to its config digest, and an image reference
  `image_digest` to the image's digest.

  A deployment release carries artifacts along with its firmware
  (`NervesHub.ManagedDeployments.ReleaseComponentArtifact`), picked from
  `release_choices/2`. Nothing here sends anything to a device.
  """

  import Ecto.Query

  alias NervesHub.AuditLogs
  alias NervesHub.AuditLogs.ProductTemplates
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ComponentArtifacts.DockerArchive
  alias NervesHub.ComponentArtifacts.ImageRegistry
  alias NervesHub.ComponentArtifacts.OCI
  alias NervesHub.ComponentArtifacts.UF2
  alias NervesHub.ComponentArtifacts.ZigbeeOTA
  alias NervesHub.Devices.Components
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceComponent
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.ReleaseComponentArtifact
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHub.Uploads
  alias NervesHub.Workers.DeleteComponentArtifact

  @typedoc "A component model, as its components report it."
  @type model :: %{:namespace => String.t(), :vendor => String.t(), :model => String.t(), optional(atom()) => any()}

  @typedoc """
  What `inspect_file/2` read from a file: its format, what the format says
  (`details`), and a key, version and label to start the form with.
  """
  @type file_info :: %{
          filename: String.t(),
          size: non_neg_integer(),
          sha256: String.t(),
          format: :uf2 | :zigbee_ota | :binary | :docker_archive,
          details: map(),
          suggested_key: String.t() | nil,
          suggested_version: String.t() | nil,
          suggested_label: String.t() | nil
        }

  @typedoc "Why a file can't be for a model. See `check_model/2`."
  @type mismatch ::
          :zigbee_ota_not_zigbee
          | {:other_manufacturer, String.t()}
          | :zigbee_needs_ota
          | {:other_family, [String.t()]}
          | :image_not_container
          | :container_needs_image

  @typedoc """
  An architecture of the devices a version would go to, as container
  platforms name it (`arm64`), and how many of them run it.
  """
  @type architecture :: %{architecture: String.t(), devices: pos_integer()}

  @typedoc """
  A registry image `look_up_image/4` found (`ImageRegistry.image/0`), with
  the architectures of the devices with this model's components, and those
  of them the image has no platform for.
  """
  @type image_info :: %{
          digest: String.t(),
          reference: String.t(),
          tag: String.t() | nil,
          manifest_digests: [String.t()],
          platforms: [String.t()],
          size: non_neg_integer() | nil,
          architectures: [architecture()],
          unsupported: [architecture()]
        }

  @doc """
  Reads the file at `path`, which was uploaded as `filename`: its size and
  SHA-256, and what its format says.

  A file that starts as a Zigbee OTA file or a UF2 file is read as one, and
  fails if it's cut short or malformed, since a device would refuse it too.
  A gzipped OCI image layout is a `:docker_archive`
  (`DockerArchive.read/2`); any other image archive, from Docker before 25
  or not gzipped, fails, since a device couldn't load it as one.
  Anything else is a `:binary`. `filename` is the name the browser sent, so
  it's kept as a base name without control characters and cut to the 255
  characters a row stores. The version is suggested from a Zigbee OTA
  header's file version, an archive's config digest, or else from a version
  number in that kept name.
  """
  @spec inspect_file(Path.t(), String.t()) ::
          {:ok, file_info()}
          | {:error,
             :empty | :not_uf2 | :too_many_families | :truncated | :size_mismatch | DockerArchive.error() | File.posix()}
  def inspect_file(path, filename) do
    with {:ok, %File.Stat{size: size}} when size > 0 <- File.stat(path),
         {:ok, prefix} <- read_prefix(path),
         {:ok, format, details} <- read_format(path, prefix, size) do
      filename = clean_filename(filename)

      {:ok,
       %{
         filename: filename,
         size: size,
         sha256: sha256(path),
         format: format,
         details: details,
         suggested_key: suggested_key(format),
         suggested_version: suggested_version(format, details, filename),
         suggested_label: if(format == :docker_archive, do: ComponentArtifact.label_from_tag(details.tag))
       }}
    else
      {:ok, %File.Stat{}} -> {:error, :empty}
      {:error, _reason} = error -> error
    end
  end

  defp clean_filename(filename) do
    name = if String.valid?(filename), do: filename, else: "file"

    name
    |> Path.basename()
    |> String.replace(~r/[\x00-\x1f\x7f]/u, "")
    |> String.codepoints()
    |> Enum.take(ComponentArtifact.max_filename_length())
    |> Enum.join()
  end

  # Long enough for a Zigbee OTA header and a tar file's first header.
  @prefix_size 512

  defp read_prefix(path) do
    case File.open(path, [:read, :binary], fn file -> IO.binread(file, @prefix_size) end) do
      {:ok, prefix} when is_binary(prefix) -> {:ok, prefix}
      {:ok, _eof_or_error} -> {:ok, ""}
      {:error, _reason} = error -> error
    end
  end

  defp read_format(path, prefix, size) do
    cond do
      ZigbeeOTA.magic?(prefix) ->
        with {:ok, header} <- ZigbeeOTA.parse(prefix, size), do: {:ok, :zigbee_ota, header}

      UF2.magic?(prefix) ->
        with {:ok, info} <- UF2.parse_file(path), do: {:ok, :uf2, info}

      DockerArchive.magic?(prefix) ->
        case DockerArchive.read(path, prefix) do
          {:ok, image} -> {:ok, :docker_archive, image}
          {:error, :not_image_archive} -> {:ok, :binary, %{}}
          {:error, _reason} = error -> error
        end

      true ->
        {:ok, :binary, %{}}
    end
  end

  defp sha256(path) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  # A version in a file name: `power-controller-1.5.1.uf2` suggests 1.5.1.
  @version_in_filename ~r/(?<![0-9A-Za-z])v?(\d+\.\d+(?:\.\d+)*(?:-[0-9A-Za-z.]+?)?)(?=\.[A-Za-z0-9]+$|$|[_\s])/

  defp suggested_key(:zigbee_ota), do: "firmware"
  defp suggested_key(:docker_archive), do: "image_id"
  defp suggested_key(_format), do: nil

  defp suggested_version(:zigbee_ota, %{file_version: file_version}, _filename), do: file_version
  defp suggested_version(:docker_archive, %{config_digest: config_digest}, _filename), do: config_digest

  defp suggested_version(_format, _details, filename) do
    case Regex.run(@version_in_filename, filename, capture: :all_but_first) do
      [version] -> version
      nil -> nil
    end
  end

  @doc """
  Whether a file `inspect_file/2` read can be for `model`.

  A Zigbee OTA file is only for a Zigbee model from the manufacturer its
  header names, and a Zigbee model takes nothing but Zigbee OTA files. An
  image archive is only for a container model, and a container model takes
  nothing but images. A UF2 file is refused for a model whose part isn't one
  of the families it's tagged with, when those are families `UF2` knows.
  Anything else is `:ok`.
  """
  @spec check_model(file_info(), model()) :: :ok | {:error, mismatch()}
  def check_model(%{format: :zigbee_ota, details: details}, %{namespace: namespace, vendor: vendor}) do
    cond do
      namespace != "zigbee" -> {:error, :zigbee_ota_not_zigbee}
      details.manufacturer_code != String.downcase(vendor) -> {:error, {:other_manufacturer, details.manufacturer_code}}
      true -> :ok
    end
  end

  def check_model(%{format: _format}, %{namespace: "zigbee"}), do: {:error, :zigbee_needs_ota}
  def check_model(%{format: :docker_archive}, %{namespace: "container"}), do: :ok
  def check_model(%{format: :docker_archive}, _model), do: {:error, :image_not_container}
  def check_model(%{format: _format}, %{namespace: "container"}), do: {:error, :container_needs_image}

  def check_model(%{format: :uf2, details: %{families: families}}, %{model: model}) do
    case UF2.check_model(families, model) do
      :mismatch -> {:error, {:other_family, families}}
      _match_or_unknown -> :ok
    end
  end

  def check_model(%{format: :binary}, _model), do: :ok

  @doc """
  The models of `models` a file `inspect_file/2` read can be for, as
  `check_model/2` judges them.
  """
  @spec matching_models(file_info(), [map()]) :: [map()]
  def matching_models(file_info, models), do: Enum.filter(models, &(check_model(file_info, &1) == :ok))

  @doc """
  A changeset for what `params` choose about a file `inspect_file/2` read
  (`ComponentArtifact.changeset/2`), on `artifact`.

  The upload form and `create/6` both use it. Some formats decide more than
  the person does, whatever `params` say. A Zigbee OTA file always fills
  `firmware`. An image archive always fills `image_id` with its config
  digest, and the digest its `index.json` points to counts too.
  """
  @spec change(file_info(), map(), ComponentArtifact.t()) :: Ecto.Changeset.t()
  def change(file_info, params, artifact \\ %ComponentArtifact{}) do
    {fields, params} = format_fields(file_info, params)

    artifact
    |> struct!([format: file_info.format] ++ fields)
    |> ComponentArtifact.changeset(params)
  end

  @doc """
  Stores the file at `path` as a version of `model` in `product`, uploaded by
  `actor`, with what `params` chose: the `key`, `version`, `label` and
  `notes` (`change/3`).

  The file is checked against the model again (`check_model/2`), and the
  model must be one the product's components report. The file is stored
  before the row is written, and removed again if the row isn't, whether the
  insert fails or raises. The row and the product's audit entry saying who
  uploaded it are written together. A person uploading it is recorded as its
  uploader; a product API key leaves that empty, as
  `AuditLogs.actor_user_id/1` says.
  """
  @spec create(Product.t(), AuditLogs.actor(), model(), file_info(), Path.t(), map()) ::
          {:ok, ComponentArtifact.t()} | {:error, Ecto.Changeset.t()} | {:error, mismatch() | :unknown_model | term()}
  def create(%Product{} = product, actor, model, file_info, path, params) do
    changeset =
      change(file_info, params, %ComponentArtifact{
        product_id: product.id,
        uploaded_by_id: AuditLogs.actor_user_id(actor),
        uuid: Ecto.UUID.generate(),
        namespace: model.namespace,
        vendor: model.vendor,
        model: model.model,
        format: file_info.format,
        details: file_info.details,
        filename: file_info.filename,
        size: file_info.size,
        sha256: file_info.sha256
      })

    with :ok <- check_model(file_info, model),
         :ok <- check_known_model(product, model),
         {:ok, artifact} <- Ecto.Changeset.apply_action(changeset, :insert),
         storage_key = storage_key(product, artifact),
         :ok <- Uploads.upload(path, storage_key) do
      insert_or_delete_file(product, actor, changeset, storage_key)
    end
  end

  # What a format decides rather than the person: the key, and for an
  # archive the version, the other digest that counts, and what was read,
  # kept under string keys as it reads back from the database.
  defp format_fields(%{format: :zigbee_ota}, params), do: {[], Map.put(params, "key", "firmware")}

  defp format_fields(%{format: :docker_archive, details: image}, params) do
    fields = [
      key: "image_id",
      version: image.config_digest,
      alternate_versions: Enum.reject([image.index_digest], &(&1 == image.config_digest)),
      details: %{
        "platform" => image.platform,
        "index_digest" => image.index_digest,
        "tag" => image.tag,
        "name" => image.name
      }
    ]

    {fields, Map.drop(params, ["key", "version"])}
  end

  defp format_fields(_file_info, params), do: {[], params}

  defp insert_or_delete_file(product, actor, changeset, storage_key) do
    changeset
    |> Ecto.Changeset.put_change(:storage_key, storage_key)
    |> insert_audited(&ProductTemplates.audit_component_artifact_uploaded(actor, product, &1))
    |> case do
      {:ok, artifact} ->
        {:ok, artifact}

      {:error, changeset} ->
        _ = Uploads.delete(storage_key)
        {:error, changeset}
    end
  rescue
    exception ->
      _ = Uploads.delete(storage_key)
      reraise exception, __STACKTRACE__
  end

  defp check_known_model(product, model) do
    if Components.model_reported?(product, model), do: :ok, else: {:error, :unknown_model}
  end

  defp storage_key(product, artifact), do: "/component_artifacts/#{product.org_id}/#{product.id}/#{artifact.uuid}"

  @doc """
  Reads `input`, what a person typed as an image of the container model
  `model`: a whole reference, or a tag or digest of the model's repository
  (`ImageRegistry.parse/2`).

  It sends nothing, so a reference that isn't the model's image is turned
  away before `look_up_image/4` reaches a registry.
  """
  @spec parse_image_reference(model(), String.t()) ::
          {:ok, ImageRegistry.image_reference()} | {:error, ImageRegistry.error()}
  def parse_image_reference(%{namespace: "container"} = model, input), do: ImageRegistry.parse(input, model)

  @doc """
  Looks up `reference`, which `parse_image_reference/2` read for the
  container model `model`, in its registry (`ImageRegistry`), with the
  architectures the model's devices run that it has no platform for.

  A missing platform is listed in `unsupported`, not an error. This sends
  requests to the registry the model names, so the caller runs it off the
  process a person is waiting on.

  ## Options

    * `:allow_private` - passed to `ImageRegistry.lookup/2`, for tests.
  """
  @spec look_up_image(Product.t(), model(), ImageRegistry.image_reference(), keyword()) ::
          {:ok, image_info()} | {:error, ImageRegistry.error()}
  def look_up_image(%Product{} = product, %{namespace: "container"} = model, reference, opts \\ []) do
    architectures = device_architectures(product, model)
    opts = Keyword.put(opts, :size_for, Enum.map(architectures, & &1.architecture))

    with {:ok, image} <- ImageRegistry.lookup(reference, opts) do
      {:ok, Map.merge(image, %{architectures: architectures, unsupported: unsupported(image.platforms, architectures)})}
    end
  end

  @doc """
  Reads `body`, an image's index saved by somebody who can pull it, as an
  image of the container model `model`, with the architectures the model's
  devices run that it has no platform for.

  It sends nothing, so it serves the private images `look_up_image/4` can't
  read. `input` is what `parse_image_reference/2` reads, for its tag and to
  check its digest against the one worked out from `body`, or `""` for
  neither. See `ImageRegistry.read_index/2`.
  """
  @spec image_from_index(Product.t(), model(), String.t(), binary()) ::
          {:ok, image_info()} | {:error, ImageRegistry.error() | :not_an_index}
  def image_from_index(%Product{} = product, %{namespace: "container"} = model, input, body) when is_binary(body) do
    input = if String.trim(input) == "", do: "@" <> OCI.digest(body), else: input

    with {:ok, reference} <- parse_image_reference(model, input),
         {:ok, image} <- ImageRegistry.read_index(reference, body) do
      architectures = device_architectures(product, model)
      {:ok, Map.merge(image, %{architectures: architectures, unsupported: unsupported(image.platforms, architectures)})}
    end
  end

  @doc """
  Adds `image`, which `look_up_image/4` or `image_from_index/4` found, as
  a version of the container model `model`, with the label and notes in
  `params`.

  It updates `image_digest` to the image's digest, and each platform's
  manifest digest under it counts too. A person adding it is recorded as
  its uploader; a product API key leaves that empty, as
  `AuditLogs.actor_user_id/1` says. Either way the product's audit log
  records who added it. `{:error, :other_image}` when `image` isn't
  `model`'s repository pinned at that digest, and `{:error, :unknown_model}`
  when no device in `product` reports a component of `model`.
  """
  @spec add_image(Product.t(), AuditLogs.actor(), model(), image_info(), map()) ::
          {:ok, ComponentArtifact.t()} | {:error, Ecto.Changeset.t()} | {:error, :unknown_model | :other_image}
  def add_image(%Product{} = product, actor, %{namespace: "container"} = model, image, params) do
    changeset =
      %ComponentArtifact{
        product_id: product.id,
        uuid: Ecto.UUID.generate(),
        namespace: model.namespace,
        vendor: model.vendor,
        model: model.model,
        key: "image_digest",
        version: image.digest,
        alternate_versions: Enum.reject(image.manifest_digests, &(&1 == image.digest)),
        format: :image_reference,
        details: %{
          "reference" => image.reference,
          "tag" => image.tag,
          "platforms" => image.platforms,
          "manifest_digests" => image.manifest_digests
        },
        size: image.size,
        uploaded_by_id: AuditLogs.actor_user_id(actor)
      }
      |> ComponentArtifact.changeset(Map.drop(params, ["key", "version"]))

    cond do
      image.reference != "#{model.vendor}/#{model.model}@#{image.digest}" -> {:error, :other_image}
      not Components.model_reported?(product, model) -> {:error, :unknown_model}
      true -> insert_audited(changeset, &ProductTemplates.audit_component_image_added(actor, product, &1))
    end
  end

  # The row, and the audit entry `audit` writes for it, in one transaction.
  defp insert_audited(changeset, audit) do
    Repo.transact(fn ->
      with {:ok, artifact} <- Repo.insert(changeset) do
        :ok = audit.(artifact)
        {:ok, artifact}
      end
    end)
  end

  @doc """
  The architectures the devices with `model`'s components run, as container
  platforms name them, most devices first.

  A device whose firmware doesn't say, or names an architecture containers
  don't, is left out.
  """
  @spec device_architectures(Product.t(), model()) :: [architecture()]
  def device_architectures(%Product{id: product_id}, %{namespace: namespace, vendor: vendor, model: model}) do
    with_model =
      DeviceComponent
      |> where([c], c.device_id == parent_as(:device).id)
      |> where(namespace: ^namespace, vendor: ^vendor, model: ^model)

    Device
    |> from(as: :device)
    |> where([d], d.product_id == ^product_id and is_nil(d.deleted_at))
    |> where(exists(with_model))
    |> group_by([d], fragment("?->>'architecture'", d.firmware_metadata))
    |> select([d], {fragment("?->>'architecture'", d.firmware_metadata), count(d.id)})
    |> Repo.all()
    |> Enum.flat_map(fn {architecture, devices} ->
      case container_architecture(architecture) do
        nil -> []
        architecture -> [{architecture, devices}]
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {architecture, counts} -> %{architecture: architecture, devices: Enum.sum(counts)} end)
    |> Enum.sort_by(&{-&1.devices, &1.architecture})
  end

  # Firmware names its architecture as the toolchain does (`aarch64`), and a
  # container platform as Go does (`arm64`).
  @container_architectures %{
    "aarch64" => "arm64",
    "arm64" => "arm64",
    "arm" => "arm",
    "armv6" => "arm",
    "armv7" => "arm",
    "armhf" => "arm",
    "x86_64" => "amd64",
    "amd64" => "amd64",
    "x86" => "386",
    "i386" => "386",
    "i686" => "386",
    "riscv64" => "riscv64",
    "ppc64le" => "ppc64le",
    "s390x" => "s390x",
    "mipsel" => "mipsle",
    "mips64el" => "mips64le"
  }

  defp container_architecture(architecture) when is_binary(architecture),
    do: Map.get(@container_architectures, String.downcase(architecture))

  defp container_architecture(_architecture), do: nil

  @doc """
  Of `architectures` (`device_architectures/2`), those none of `platforms`
  can run on.
  """
  @spec unsupported([String.t()], [architecture()]) :: [architecture()]
  def unsupported(platforms, architectures) do
    supported = MapSet.new(platforms, &OCI.architecture/1)
    Enum.reject(architectures, &MapSet.member?(supported, &1.architecture))
  end

  @doc """
  Every version uploaded for `model` in `product`, by key, newest first.
  """
  @spec list_for_model(Product.t(), model()) :: [ComponentArtifact.t()]
  def list_for_model(%Product{id: product_id}, %{namespace: namespace, vendor: vendor, model: model}) do
    ComponentArtifact
    |> where(product_id: ^product_id, namespace: ^namespace, vendor: ^vendor, model: ^model)
    |> order_by(asc: :key, desc: :inserted_at, desc: :id)
    |> preload(:uploaded_by)
    |> Repo.all()
  end

  @type sent_by() :: %{
          groups: [%{name: String.t(), version: String.t()}],
          released?: boolean()
        }

  @doc """
  Which deployment groups' current releases carry each of `artifacts`, keyed
  by artifact id.

  `groups` lists those groups sorted by name, each with its release's firmware
  version. `released?` says whether any release, current or not, has carried it.
  """
  @spec sent_by([ComponentArtifact.t()]) :: %{pos_integer() => sent_by()}
  def sent_by([]), do: %{}

  def sent_by(artifacts) do
    ids = Enum.map(artifacts, & &1.id)

    rows =
      ReleaseComponentArtifact
      |> where([rca], rca.component_artifact_id in ^ids)
      |> join(:inner, [rca], r in assoc(rca, :deployment_release))
      |> join(:inner, [_rca, r], dg in DeploymentGroup, on: dg.id == r.deployment_group_id)
      |> join(:inner, [_rca, r], f in assoc(r, :firmware))
      |> select([rca, r, dg, f], %{
        artifact_id: rca.component_artifact_id,
        current?: dg.current_deployment_release_id == r.id,
        name: dg.name,
        version: f.version
      })
      |> Repo.all()
      |> Enum.group_by(& &1.artifact_id)

    Map.new(ids, fn id ->
      found = Map.get(rows, id, [])

      groups =
        found
        |> Enum.filter(& &1.current?)
        |> Enum.map(&Map.take(&1, [:name, :version]))
        |> Enum.sort_by(& &1.name)

      {id, %{groups: groups, released?: found != []}}
    end)
  end

  @doc "The version of `product` with the UUID `uuid`, or `nil`."
  @spec get(Product.t(), String.t()) :: ComponentArtifact.t() | nil
  def get(%Product{id: product_id}, uuid) do
    case Ecto.UUID.cast(uuid) do
      {:ok, uuid} -> Repo.get_by(ComponentArtifact, product_id: product_id, uuid: uuid)
      :error -> nil
    end
  end

  @doc """
  The versions of `product` with these UUIDs, each found once.

  `{:error, :not_found}` if any UUID is malformed or names nothing in it.
  """
  @spec get_all(Product.t(), [String.t()]) :: {:ok, [ComponentArtifact.t()]} | {:error, :not_found}
  def get_all(%Product{id: product_id}, uuids) when is_list(uuids) do
    with {:ok, uuids} <- cast_uuids(uuids) do
      artifacts =
        ComponentArtifact
        |> where([a], a.product_id == ^product_id and a.uuid in ^uuids)
        |> Repo.all()

      if length(artifacts) == length(uuids), do: {:ok, artifacts}, else: {:error, :not_found}
    end
  end

  defp cast_uuids(uuids) do
    Enum.reduce_while(uuids, {:ok, []}, fn uuid, {:ok, cast} ->
      case is_binary(uuid) && Ecto.UUID.cast(uuid) do
        {:ok, uuid} -> {:cont, {:ok, [uuid | cast]}}
        _ -> {:halt, {:error, :not_found}}
      end
    end)
    |> case do
      {:ok, cast} -> {:ok, Enum.uniq(cast)}
      error -> error
    end
  end

  @doc "Every version uploaded in `product`, by model and key, newest first."
  @spec list(Product.t()) :: [ComponentArtifact.t()]
  def list(%Product{id: product_id}) do
    ComponentArtifact
    |> where(product_id: ^product_id)
    |> order_by(asc: :namespace, asc: :vendor, asc: :model, asc: :key, desc: :inserted_at, desc: :id)
    |> Repo.all()
  end

  @typedoc """
  One `versions` key of a model a release can carry an artifact for: how
  many of the model's components on the group's devices report it, the
  version most of them report (`nil` when none do), and the versions
  uploaded for it, newest first.
  """
  @type key_choice :: %{
          key: String.t(),
          reporting: non_neg_integer(),
          version: String.t() | nil,
          artifacts: [ComponentArtifact.t()]
        }

  @typedoc """
  A model on a deployment group's devices: its names, how many of its
  components there are and on how many devices, and the keys a release can
  carry an artifact for (`[]` when nothing is uploaded for it).
  """
  @type model_choice :: %{
          namespace: String.t(),
          vendor: String.t(),
          model: String.t(),
          vendor_name: String.t() | nil,
          model_name: String.t() | nil,
          count: non_neg_integer(),
          devices: non_neg_integer(),
          keys: [key_choice()]
        }

  @doc """
  What a new release of `deployment_group` can carry: every model its
  devices' components report, most common first, each with the keys that
  have versions uploaded and what the components run under them now.

  At most `Components.max_models/0` models, as on the Components page.
  """
  @spec release_choices(Product.t(), DeploymentGroup.t()) :: [model_choice()]
  def release_choices(%Product{id: product_id} = product, %DeploymentGroup{id: deployment_group_id}) do
    base =
      DeviceComponent
      |> join(:inner, [c], d in Device, on: d.id == c.device_id)
      |> where([c, d], c.product_id == ^product_id and d.deployment_id == ^deployment_group_id)
      |> where([_c, d], is_nil(d.deleted_at))

    models =
      base
      |> group_by([c], [c.namespace, c.vendor, c.model])
      |> select([c], %{
        namespace: c.namespace,
        vendor: c.vendor,
        model: c.model,
        vendor_name: max(c.vendor_name),
        model_name: max(c.model_name),
        count: count(c.id),
        devices: count(c.device_id, :distinct)
      })
      |> order_by([c], desc: count(c.id), asc: c.namespace, asc: c.vendor, asc: c.model)
      |> limit(^Components.max_models())
      |> Repo.all()

    # Newest first within each slot, as `list/1` orders them.
    artifacts = Enum.group_by(list(product), &slot/1)
    reported = reported_versions(base, artifacts)

    Enum.map(models, fn model ->
      keys =
        artifacts
        |> Map.keys()
        |> Enum.filter(&(Tuple.delete_at(&1, 3) == {model.namespace, model.vendor, model.model}))
        |> Enum.map(fn {_namespace, _vendor, _model, key} = slot ->
          versions = Map.get(reported, slot, [])

          %{
            key: key,
            reporting: Enum.sum_by(versions, &elem(&1, 1)),
            version: versions |> List.first({nil, 0}) |> elem(0),
            artifacts: Map.fetch!(artifacts, slot)
          }
        end)
        |> Enum.sort_by(&{&1.key != "firmware", &1.key})

      Map.put(model, :keys, keys)
    end)
  end

  # For each model and key some version is uploaded for, the versions the
  # group's components report under it, most common first.
  defp reported_versions(_base, artifacts) when map_size(artifacts) == 0, do: %{}

  defp reported_versions(base, artifacts) do
    keys = artifacts |> Map.keys() |> Enum.map(&elem(&1, 3)) |> Enum.uniq()

    base
    |> join(:inner, [c], v in fragment("jsonb_each_text(?)", c.versions), on: true)
    |> where([_c, _d, v], v.key in ^keys)
    |> group_by([c, _d, v], [c.namespace, c.vendor, c.model, v.key, v.value])
    |> select([c, _d, v], {{c.namespace, c.vendor, c.model, v.key}, {v.value, count()}})
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {slot, versions} -> {slot, Enum.sort_by(versions, &elem(&1, 1), :desc)} end)
  end

  @doc """
  The model and key an artifact fills, of which a release carries at most one.
  """
  @spec slot(ComponentArtifact.t() | ReleaseComponentArtifact.t()) :: {String.t(), String.t(), String.t(), String.t()}
  def slot(%{namespace: namespace, vendor: vendor, model: model, key: key}), do: {namespace, vendor, model, key}

  @doc """
  Deletes `artifact` from `product` for `actor`, and its file once the row is
  gone (an image added by reference has none). The product's audit entry
  saying who deleted it is written with the delete.

  Refused with `{:error, :in_release}` while a deployment release carries
  it: a release keeps naming what it carried. `{:error, :already_deleted}`
  when somebody else deleted it first.
  """
  @spec delete(Product.t(), AuditLogs.actor(), ComponentArtifact.t()) ::
          {:ok, ComponentArtifact.t()} | {:error, :in_release | :already_deleted | term()}
  def delete(%Product{id: product_id} = product, actor, %ComponentArtifact{product_id: product_id} = artifact) do
    Repo.transact(fn ->
      with {:ok, artifact} <- delete_unless_released(ComponentArtifact.delete_changeset(artifact)),
           :ok <- delete_file(artifact) do
        :ok = ProductTemplates.audit_component_artifact_deleted(actor, product, artifact)
        {:ok, artifact}
      end
    end)
  end

  defp delete_file(%ComponentArtifact{storage_key: nil}), do: :ok

  defp delete_file(%ComponentArtifact{storage_key: storage_key}) do
    with {:ok, _job} <- %{storage_key: storage_key} |> DeleteComponentArtifact.new() |> Oban.insert(), do: :ok
  end

  defp delete_unless_released(changeset) do
    in_release_constraint = ComponentArtifact.in_release_constraint()

    case Repo.delete(changeset, stale_error_field: :id) do
      {:ok, artifact} ->
        {:ok, artifact}

      {:error, %{errors: [id: {_message, [constraint: :foreign, constraint_name: ^in_release_constraint]}]}} ->
        {:error, :in_release}

      {:error, %{errors: [id: {_message, [stale: true]}]}} ->
        {:error, :already_deleted}

      error ->
        error
    end
  end
end

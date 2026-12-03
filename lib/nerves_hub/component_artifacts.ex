defmodule NervesHub.ComponentArtifacts do
  @moduledoc """
  The files a product's components can be updated to (`ComponentArtifact`),
  one version of one model's `versions` key at a time.

  Uploading is two steps: `inspect_file/2` reads the file as soon as it's
  picked, so the caller can show what's in it and suggest a version, then
  `create/6` stores it once the key and version are chosen. `check_model/2`
  says whether a file can be for a model before anything is stored, and
  `create/6` checks it again.

  A deployment release carries artifacts along with its firmware
  (`NervesHub.ManagedDeployments.ReleaseComponentArtifact`), picked from
  `release_choices/2`. Nothing here sends anything to a device.
  """

  import Ecto.Query

  alias NervesHub.Accounts.User
  alias NervesHub.ComponentArtifacts.ComponentArtifact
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
  (`details`), and a version and key to start the form with.
  """
  @type file_info :: %{
          filename: String.t(),
          size: non_neg_integer(),
          sha256: String.t(),
          format: :uf2 | :zigbee_ota | :binary,
          details: map(),
          suggested_key: String.t() | nil,
          suggested_version: String.t() | nil
        }

  @typedoc "Why a file can't be for a model. See `check_model/2`."
  @type mismatch ::
          :zigbee_ota_not_zigbee
          | {:other_manufacturer, String.t()}
          | :zigbee_needs_ota
          | {:other_family, [String.t()]}

  @doc """
  Reads the file at `path`, which was uploaded as `filename`: its size and
  SHA-256, and what its format says.

  A file that starts as a Zigbee OTA file or a UF2 file is read as one, and
  fails if it's cut short or malformed, since a device would refuse it too.
  Anything else is a `:binary`. The version is suggested from a Zigbee OTA
  header's file version, or else from a version number in the file name.

  `filename` is the name the browser sent, so it's kept as a base name
  without control characters, cut to the 255 characters a row stores.
  """
  @spec inspect_file(Path.t(), String.t()) ::
          {:ok, file_info()}
          | {:error, :empty | :not_uf2 | :too_many_families | :truncated | :size_mismatch | File.posix()}
  def inspect_file(path, filename) do
    with {:ok, %File.Stat{size: size}} when size > 0 <- File.stat(path),
         {:ok, prefix} <- read_prefix(path),
         {:ok, format, details} <- read_format(path, prefix, size) do
      {:ok,
       %{
         filename: clean_filename(filename),
         size: size,
         sha256: sha256(path),
         format: format,
         details: details,
         suggested_key: if(format == :zigbee_ota, do: "firmware"),
         suggested_version: suggested_version(format, details, filename)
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
    |> String.slice(0, ComponentArtifact.max_filename_length())
  end

  defp read_prefix(path) do
    case File.open(path, [:read, :binary], fn file -> IO.binread(file, ZigbeeOTA.header_size()) end) do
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

  defp suggested_version(:zigbee_ota, %{file_version: file_version}, _filename), do: file_version

  defp suggested_version(_format, _details, filename) do
    case Regex.run(@version_in_filename, Path.basename(filename), capture: :all_but_first) do
      [version] -> version
      nil -> nil
    end
  end

  @doc """
  Whether a file `inspect_file/2` read can be for `model`.

  A Zigbee OTA file is only for a Zigbee model from the manufacturer its
  header names, and a Zigbee model takes nothing but Zigbee OTA files. A UF2
  file is refused for a model whose part isn't one of the families it's
  tagged with, when those are families `UF2` knows. Anything else is `:ok`.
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
  (`ComponentArtifact.changeset/2`), on `artifact`, for the upload form and
  `create/6` alike. A Zigbee OTA file always fills `firmware`, whatever
  `params` say.
  """
  @spec change(file_info(), map(), ComponentArtifact.t()) :: Ecto.Changeset.t()
  def change(file_info, params, artifact \\ %ComponentArtifact{}) do
    params = if file_info.format == :zigbee_ota, do: Map.put(params, "key", "firmware"), else: params

    ComponentArtifact.changeset(artifact, params)
  end

  @doc """
  Stores the file at `path` as a version of `model` in `product`, uploaded by
  `user`, with what `params` chose: the `key`, `version`, `label` and
  `notes` (`change/3`).

  The file is checked against the model again (`check_model/2`), and the
  model must be one the product's components report. The file is stored
  before the row is written, and removed again if the row isn't, whether the
  insert fails or raises.
  """
  @spec create(Product.t(), User.t(), model(), file_info(), Path.t(), map()) ::
          {:ok, ComponentArtifact.t()} | {:error, Ecto.Changeset.t()} | {:error, mismatch() | :unknown_model | term()}
  def create(%Product{} = product, %User{} = user, model, file_info, path, params) do
    changeset =
      change(file_info, params, %ComponentArtifact{
        product_id: product.id,
        uploaded_by_id: user.id,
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
      insert_or_delete_file(changeset, storage_key)
    end
  end

  defp insert_or_delete_file(changeset, storage_key) do
    changeset
    |> Ecto.Changeset.put_change(:storage_key, storage_key)
    |> Repo.insert()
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
  Which deployment groups send each of `artifacts` now, keyed by artifact
  id: the groups whose current release carries it, by name, each with its
  release's firmware version. `released?` says whether any release, current
  or not, has carried it.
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

  @doc """
  How many versions are uploaded for each model in `product`, keyed by
  `{namespace, vendor, model}`.
  """
  @spec counts_by_model(Product.t()) :: %{{String.t(), String.t(), String.t()} => non_neg_integer()}
  def counts_by_model(%Product{id: product_id}) do
    ComponentArtifact
    |> where(product_id: ^product_id)
    |> group_by([a], [a.namespace, a.vendor, a.model])
    |> select([a], {{a.namespace, a.vendor, a.model}, count(a.id)})
    |> Repo.all()
    |> Map.new()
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
  The versions of `product` with these UUIDs, each found once, or
  `{:error, :not_found}` if any of them names nothing in it.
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

  @doc "The versions of `product` with these IDs. An ID that names nothing in it is left out."
  @spec get_by_ids(Product.t(), [pos_integer()]) :: [ComponentArtifact.t()]
  def get_by_ids(%Product{id: product_id}, ids) do
    ComponentArtifact
    |> where([a], a.product_id == ^product_id and a.id in ^ids)
    |> Repo.all()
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
            reporting: versions |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
            version: versions |> List.first({nil, 0}) |> elem(0),
            artifacts: artifacts |> Map.fetch!(slot) |> Enum.sort_by(&{&1.inserted_at, &1.id}, :desc)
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
  The model and key an artifact fills, which a release carries one artifact
  for at most.
  """
  @spec slot(ComponentArtifact.t()) :: {String.t(), String.t(), String.t(), String.t()}
  def slot(%{namespace: namespace, vendor: vendor, model: model, key: key}), do: {namespace, vendor, model, key}

  @doc """
  Deletes `artifact`, and its file once the row is gone.

  Refused with `{:error, :in_release}` while a deployment release carries
  it: a release keeps naming what it carried.
  """
  @spec delete(ComponentArtifact.t()) :: {:ok, ComponentArtifact.t()} | {:error, :in_release | term()}
  def delete(%ComponentArtifact{} = artifact) do
    changeset =
      artifact
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.foreign_key_constraint(:id,
        name: :deployment_release_component_artifacts_artifact_fkey,
        message: "is in a release"
      )

    Repo.transact(fn ->
      with {:ok, artifact} <- delete_unless_released(changeset),
           {:ok, _job} <- %{storage_key: artifact.storage_key} |> DeleteComponentArtifact.new() |> Oban.insert() do
        {:ok, artifact}
      end
    end)
  end

  defp delete_unless_released(changeset) do
    case Repo.delete(changeset) do
      {:ok, artifact} -> {:ok, artifact}
      {:error, %{errors: [id: {"is in a release", _}]}} -> {:error, :in_release}
      error -> error
    end
  end
end

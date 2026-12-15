defmodule NervesHub.ScriptRunners do
  @moduledoc """
  Running one script across many of a product's devices, and recording what each
  device said.

  A run resolves its targets up front: every matching device gets a
  `ScriptRunnerDevice` row at `:pending`. `NervesHub.Workers.ScriptRunnerDispatch`
  paces each run, and `NervesHub.Workers.ScriptRunnerDevice` runs the script on one
  device. The queue is rows in Postgres, so a run survives the node that started
  it. Nothing here updates a run's `text`: a run is a record of what ran.
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias Ecto.Multi
  alias NervesHub.Accounts.Scope
  alias NervesHub.Accounts.User
  alias NervesHub.AuditLogs.ProductTemplates
  alias NervesHub.Devices.Device
  alias NervesHub.Filtering, as: CommonFiltering
  alias NervesHub.ManagedDeployments
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHub.ScriptRunners.PubSub
  alias NervesHub.ScriptRunners.ScriptRunner
  alias NervesHub.ScriptRunners.ScriptRunnerDevice
  alias NervesHub.ScriptRunners.ScriptRunnerDeviceFiltering
  alias NervesHub.ScriptRunners.ScriptRunnerFiltering
  alias NervesHub.Workers.ScriptRunnerDispatch

  # Keeps a fleet-wide run from building one multi-megabyte insert.
  @insert_chunk_size 5_000

  # `oban_jobs.worker` stores the worker as a string.
  @device_worker "NervesHub.Workers.ScriptRunnerDevice"
  @dispatch_worker "NervesHub.Workers.ScriptRunnerDispatch"

  # Job states that can still run. See `release_stale_devices/2`.
  @live_job_states ~w(available scheduled executing retryable)

  # Per device. 50,000 devices at the cap is about 1.6GB.
  @max_output_bytes 32_768
  @truncated_marker "[output truncated at 32 KB]"

  # At the output cap, at most about 16MB held per page.
  @export_page_size 500

  # Each run keeps at least one device in flight, so without a cap one product
  # could hold more than its share of the dispatch ceiling by starting many runs.
  @max_active_runs 50

  @doc """
  Create a run, a row per targeted device, and its dispatch job, in one
  transaction.

  Returns the run and any identifiers that matched no device. Refused with
  `:too_many_active_runs` once the product has `max_active_runs/0` runs pending
  or running. Two concurrent creates can each pass the check, so the cap can be
  passed by a few.
  """
  @spec create(Scope.t(), User.t(), map()) ::
          {:ok, ScriptRunner.t(), [String.t()]}
          | {:error, Changeset.t()}
          | {:error, :no_devices}
          | {:error, :too_many_active_runs}
  def create(%Scope{product: %Product{} = product}, user, params) do
    create(product, user, params)
  end

  @spec create(Product.t(), User.t(), map()) ::
          {:ok, ScriptRunner.t(), [String.t()]}
          | {:error, Changeset.t()}
          | {:error, :no_devices}
          | {:error, :too_many_active_runs}
  def create(%Product{} = product, user, params) do
    product
    |> ScriptRunner.create_changeset(user, params)
    |> create_from(product, user)
  end

  @doc """
  How many runs a product may have pending or running at once.
  """
  @spec max_active_runs() :: 50
  def max_active_runs(), do: @max_active_runs

  # Shared by `create/3` and `rerun/3`, which differ only in the changeset.
  defp create_from(changeset, product, user) do
    with :ok <- ensure_run_capacity(product),
         {:ok, runner} <- Changeset.apply_action(changeset, :insert),
         {device_ids, unmatched} = resolve_targets(product, runner.filter_type, runner.filter),
         :ok <- ensure_targets(device_ids) do
      insert(changeset, product, user, device_ids, unmatched)
    end
  end

  defp ensure_targets([]), do: {:error, :no_devices}
  defp ensure_targets(_device_ids), do: :ok

  defp ensure_run_capacity(%Product{id: product_id}) do
    active =
      ScriptRunner
      |> where([sr], sr.product_id == ^product_id and sr.status in [:pending, :running])
      |> Repo.aggregate(:count)

    if active < @max_active_runs, do: :ok, else: {:error, :too_many_active_runs}
  end

  # One transaction, or a run could exist with no dispatch job to work it.
  defp insert(changeset, product, user, device_ids, unmatched) do
    Multi.new()
    |> Multi.insert(:runner, Changeset.put_change(changeset, :device_count, length(device_ids)))
    |> Multi.run(:devices, fn repo, %{runner: runner} ->
      {:ok, insert_device_rows(repo, runner, device_ids)}
    end)
    |> Oban.insert(:dispatch, fn %{runner: runner} ->
      ScriptRunnerDispatch.new(%{script_runner_id: runner.id})
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{runner: runner}} ->
        :ok = ProductTemplates.audit_script_runner_created(user, product, runner)

        {:ok, runner, unmatched}

      {:error, _step, changeset, _changes} ->
        {:error, changeset}
    end
  end

  defp insert_device_rows(repo, runner, device_ids) do
    # `insert_all` doesn't cast, and `timestamps()` here is `:naive_datetime`.
    now = NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)

    device_ids
    |> Enum.chunk_every(@insert_chunk_size)
    |> Enum.reduce(0, fn chunk, count ->
      rows =
        Enum.map(chunk, fn device_id ->
          %{
            script_runner_id: runner.id,
            device_id: device_id,
            status: :pending,
            inserted_at: now,
            updated_at: now
          }
        end)

      {inserted, nil} = repo.insert_all(ScriptRunnerDevice, rows)

      count + inserted
    end)
  end

  @doc """
  The device ids a filter selects, and the identifiers that matched no device
  (always `[]` for other filter types).
  """
  @spec resolve_targets(Product.t(), ScriptRunner.filter_type(), map()) :: {[integer()], [String.t()]}
  def resolve_targets(%Product{} = product, :identifiers, filter) do
    found =
      product
      |> targets_query(:identifiers, filter)
      |> select([d], {d.id, d.identifier})
      |> Repo.all()

    {Enum.map(found, &elem(&1, 0)), filter.identifiers -- Enum.map(found, &elem(&1, 1))}
  end

  def resolve_targets(%Product{} = product, filter_type, filter) do
    device_ids =
      product
      |> targets_query(filter_type, filter)
      |> select([d], d.id)
      |> Repo.all()

    {device_ids, []}
  end

  @doc """
  How many devices a filter selects, how many are connected, and which named
  identifiers match none.

  For the new-run form, which asks on every change, so it counts in the database
  rather than loading the devices.
  """
  @spec target_summary(Product.t(), ScriptRunner.filter_type(), map()) :: %{
          device_count: non_neg_integer(),
          online_count: non_neg_integer(),
          unmatched: [String.t()]
        }
  def target_summary(%Product{} = product, filter_type, filter) do
    {device_count, online_count} =
      product
      |> targets_query(filter_type, filter)
      |> join(:left, [d], dc in assoc(d, :latest_connection), as: :latest_connection)
      |> select([latest_connection: dc], {count(), filter(count(), dc.status == :connected)})
      |> Repo.one()

    %{
      device_count: device_count,
      online_count: online_count,
      unmatched: unmatched_identifiers(product, filter_type, filter)
    }
  end

  defp unmatched_identifiers(product, :identifiers, filter) do
    found =
      product
      |> targets_query(:identifiers, filter)
      |> select([d], d.identifier)
      |> Repo.all()

    filter.identifiers -- found
  end

  defp unmatched_identifiers(_product, _filter_type, _filter), do: []

  defp targets_query(product, :identifiers, filter) do
    product
    |> targetable_devices()
    |> where([d], d.identifier in ^filter.identifiers)
  end

  defp targets_query(product, :tags, filter) do
    product
    |> targetable_devices()
    |> where_matching_tags(filter.tags, filter.tag_operator)
  end

  defp targets_query(product, :deployment_groups, filter) do
    product
    |> targetable_devices()
    |> where([d], d.deployment_id in ^filter.deployment_group_ids)
  end

  # Soft-deleted devices are never targeted.
  defp targetable_devices(product) do
    Device
    |> where([d], d.product_id == ^product.id)
    |> where([d], is_nil(d.deleted_at))
  end

  # Exact array matches, like deployment group conditions, not the device
  # filters' substring ILIKE. No fallback clause: an unknown operator must crash
  # rather than target a fleet nobody chose.
  #
  # `:or` -- the device has at least one of the tags.
  defp where_matching_tags(query, tags, :or) do
    where(query, [d], fragment("?::text[] && tags::text[]", ^tags))
  end

  # `:and` -- the device has all of them.
  defp where_matching_tags(query, tags, :and) do
    where(query, [d], fragment("?::text[] <@ tags::text[]", ^tags))
  end

  @doc """
  Start a new run with an existing run's settings, leaving the original untouched.

  The filter is re-resolved, so the new run targets what matches now (see
  `rerun_preview/2`). It is named `"<name> copy N"`, and its description notes the
  original.

  Only a `:completed` run can be rerun; otherwise `{:error, :not_completed}`.
  Checked on the struct passed in, which is safe because `:completed` is final.
  """
  @spec rerun(Scope.t() | Product.t(), User.t(), ScriptRunner.t()) ::
          {:ok, ScriptRunner.t(), [String.t()]}
          | {:error, Changeset.t()}
          | {:error, :no_devices}
          | {:error, :not_completed}
          | {:error, :too_many_active_runs}
  def rerun(%Scope{product: product}, user, runner), do: rerun(product, user, runner)

  def rerun(%Product{}, _user, %ScriptRunner{status: status}) when status != :completed do
    {:error, :not_completed}
  end

  def rerun(%Product{} = product, user, %ScriptRunner{} = runner) do
    case create_rerun(product, user, runner) do
      # Two concurrent reruns can pick the same `copy N`. Retry once.
      {:error, %Changeset{} = changeset} = error ->
        if Keyword.has_key?(changeset.errors, :name) do
          create_rerun(product, user, runner)
        else
          error
        end

      result ->
        result
    end
  end

  defp create_rerun(product, user, runner) do
    product
    |> ScriptRunner.create_changeset(user, rerun_params(product, runner))
    |> ScriptRunner.rerun_of_changeset(runner)
    |> create_from(product, user)
  end

  # Room for " copy " and six digits within the 255-character name limit.
  @copy_base_max 255 - String.length(" copy 999999")

  @doc """
  The name a rerun of this run would take: `"<name> copy <n>"`.

  `n` is the lowest number unused in the product. An existing suffix is replaced,
  so rerunning "Reboot copy 1" gives "Reboot copy 2".
  """
  @spec copy_name(Product.t(), String.t()) :: String.t()
  def copy_name(%Product{} = product, name) when is_binary(name) do
    base = name |> base_name() |> String.slice(0, @copy_base_max)
    taken = MapSet.new(names_starting_with(product, base))

    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(&"#{base} copy #{&1}")
    |> Enum.find(&(!MapSet.member?(taken, &1)))
  end

  defp base_name(name), do: String.replace(name, ~r/ copy \d+$/, "")

  defp names_starting_with(product, base) do
    pattern = "#{escape_like(base)} copy %"

    ScriptRunner
    |> where([sr], sr.product_id == ^product.id)
    |> where([sr], like(sr.name, ^pattern))
    |> select([sr], sr.name)
    |> Repo.all()
  end

  # Run names are operator input and may contain LIKE wildcards.
  defp escape_like(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  @doc """
  What a rerun would target now, against what the original targeted, for the
  rerun modal.

  Besides both counts:

    * `:unmatched_identifiers` - identifiers that match no device now
    * `:deployment_groups` - one entry per stored group id, with its name and
      device count, or `missing?: true` if the group was deleted
  """
  @spec rerun_preview(Scope.t() | Product.t(), ScriptRunner.t()) :: map()
  def rerun_preview(%Scope{product: product}, runner), do: rerun_preview(product, runner)

  def rerun_preview(%Product{} = product, %ScriptRunner{} = runner) do
    {device_ids, unmatched} = resolve_targets(product, runner.filter_type, runner.filter)

    %{
      filter_type: runner.filter_type,
      filter: runner.filter,
      previous_device_count: runner.device_count,
      new_device_count: length(device_ids),
      unmatched_identifiers: unmatched,
      deployment_groups: deployment_group_preview(product, runner)
    }
  end

  # Sorted by name, with deleted groups last.
  defp deployment_group_preview(product, %ScriptRunner{filter_type: :deployment_groups} = runner) do
    ids = runner.filter.deployment_group_ids
    groups = Map.new(ManagedDeployments.get_deployment_groups_by_ids(product, ids), &{&1.id, &1})
    counts = device_counts_by_deployment_group(product, ids)

    ids
    |> Enum.map(fn id ->
      case groups[id] do
        nil -> %{id: id, name: nil, device_count: 0, missing?: true}
        group -> %{id: id, name: group.name, device_count: Map.get(counts, id, 0), missing?: false}
      end
    end)
    |> Enum.sort_by(&{&1.missing?, &1.name})
  end

  defp deployment_group_preview(_product, _runner), do: []

  # Same scope as `targets_query/3`, so the per-group counts add up to the total.
  defp device_counts_by_deployment_group(product, ids) do
    product
    |> targetable_devices()
    |> where([d], d.deployment_id in ^ids)
    |> group_by([d], d.deployment_id)
    |> select([d], {d.deployment_id, count(d.id)})
    |> Repo.all()
    |> Map.new()
  end

  defp rerun_params(product, %ScriptRunner{} = runner) do
    %{
      name: copy_name(product, runner.name),
      description: copied_from_description(runner),
      text: runner.text,
      language: runner.language,
      filter_type: runner.filter_type,
      filter: Map.from_struct(runner.filter)
    }
  end

  # Appended to the original's description, not replacing it.
  defp copied_from_description(%ScriptRunner{description: description} = runner) when description in [nil, ""] do
    "copied from #{runner.name}"
  end

  # The original is cut short if the note would push it over the length limit.
  defp copied_from_description(%ScriptRunner{} = runner) do
    note = "\ncopied from #{runner.name}"
    room = ScriptRunner.max_description_length() - String.length(note)

    String.slice(runner.description, 0, room) <> note
  end

  @doc """
  A product's runs, paginated and filtered for the listing.

  Newest first by default. Rows leave out `filter` and `text`, which the listing
  doesn't show and which can be large.
  """
  @spec filter(Scope.t() | Product.t(), map()) :: {[ScriptRunner.t()], Flop.Meta.t()}
  def filter(scope_or_product, opts \\ %{})

  def filter(%Scope{product: product}, opts), do: filter(product, opts)

  def filter(%Product{} = product, opts) do
    opts = Map.put_new(opts, :sort, {:desc, :inserted_at})

    # Named for `ScriptRunnerFiltering.problem_devices/0`'s `parent_as`.
    from(sr in ScriptRunner, as: :script_runner)
    |> select([sr], struct(sr, ^ScriptRunner.listing_fields()))
    |> CommonFiltering.filter(product, opts)
  end

  @doc """
  The listing's outcome chip counts for a search, in one query.

  `:problems` overlaps `:running` (but not `:completed`), so they don't sum to
  `:all`.
  """
  @spec outcome_counts(Scope.t() | Product.t(), String.t()) :: %{
          all: non_neg_integer(),
          running: non_neg_integer(),
          problems: non_neg_integer(),
          completed: non_neg_integer()
        }
  def outcome_counts(scope_or_product, search \\ "")

  def outcome_counts(%Scope{product: product}, search), do: outcome_counts(product, search)

  def outcome_counts(%Product{} = product, search) do
    from(sr in ScriptRunner, as: :script_runner)
    |> where([sr], sr.product_id == ^product.id)
    |> ScriptRunnerFiltering.build_filters(%{search: search})
    |> select([sr], %{
      all: count(),
      running: filter(count(), sr.status in [:pending, :running]),
      problems: filter(count(), exists(ScriptRunnerFiltering.problem_devices())),
      completed: filter(count(), sr.status == :completed and not exists(ScriptRunnerFiltering.problem_devices()))
    })
    |> Repo.one()
  end

  @doc """
  `status_counts/1` for several runs, keyed by run id, in one query. Runs with no
  device rows are left out.
  """
  @spec status_counts_by_run([integer()]) :: %{integer() => %{ScriptRunnerDevice.status() => non_neg_integer()}}
  def status_counts_by_run([]), do: %{}

  def status_counts_by_run(run_ids) do
    ScriptRunnerDevice
    |> where([srd], srd.script_runner_id in ^run_ids)
    |> group_by([srd], [srd.script_runner_id, srd.status])
    |> select([srd], {srd.script_runner_id, srd.status, count(srd.id)})
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_id, status, count} -> {status, count} end)
    |> Map.new(fn {id, counts} -> {id, Map.new(counts)} end)
  end

  @doc """
  Update a run's description, the only field editable after creation.
  """
  @spec update_description(ScriptRunner.t(), String.t() | nil) ::
          {:ok, ScriptRunner.t()} | {:error, Changeset.t()}
  def update_description(%ScriptRunner{} = runner, description) do
    runner
    |> ScriptRunner.description_changeset(%{description: description})
    |> Repo.update()
  end

  @doc """
  Delete a run. Its device rows go by foreign key cascade.

  The run's device jobs are cancelled in the same transaction. One already
  executing is killed, though its script may have reached the device. A job that
  slips through finds no row to mark sent and sends nothing. The dispatch job
  cancels itself on its next pass.
  """
  @spec delete(ScriptRunner.t(), User.t(), Product.t()) ::
          {:ok, ScriptRunner.t()} | {:error, Changeset.t()}
  def delete(%ScriptRunner{} = runner, %User{} = user, %Product{} = product) do
    Repo.transact(fn ->
      {:ok, _cancelled} = Oban.cancel_all_jobs(device_jobs(runner.id))

      Repo.delete(runner)
    end)
    |> case do
      {:ok, deleted} ->
        :ok = ProductTemplates.audit_script_runner_deleted(user, product, deleted)

        {:ok, deleted}

      error ->
        error
    end
  end

  # Any state; `Oban.cancel_all_jobs/1` skips finished jobs.
  defp device_jobs(runner_id) do
    from(j in Oban.Job,
      where: j.worker == ^@device_worker,
      where: fragment("(? ->> 'script_runner_id')::bigint = ?", j.args, ^runner_id)
    )
  end

  @doc """
  Fetch a run in a product, with `created_by` and `rerun_of` preloaded.

  `rerun_of` is `nil` unless the run is a rerun whose original still exists.
  """
  @spec get_by_id!(Scope.t() | Product.t(), integer() | String.t()) :: ScriptRunner.t()
  def get_by_id!(%Scope{product: product}, id), do: get_by_id!(product, id)

  def get_by_id!(%Product{} = product, id) do
    ScriptRunner
    |> where([sr], sr.id == ^id and sr.product_id == ^product.id)
    |> preload([:rerun_of, :created_by])
    |> Repo.one!()
  end

  @doc """
  A run's script, or `nil` if the run is gone.

  Device jobs read it here because `oban_jobs` has a btree index over `args`,
  which caps them at 2704 bytes.
  """
  @spec script_text(integer()) :: String.t() | nil
  def script_text(runner_id) do
    ScriptRunner
    |> where([sr], sr.id == ^runner_id)
    |> select([sr], sr.text)
    |> Repo.one()
  end

  @doc """
  The columns a device-results export carries, in order.
  """
  @spec export_csv_header() :: [String.t(), ...]
  def export_csv_header(), do: ["identifier", "status", "finished_at", "output"]

  @doc """
  Feed a run's device results to `callback` one row at a time, ordered by
  identifier.

  Each page is its own short query (keyset pagination). No transaction or cursor is
  held, so a slow download doesn't hold a pooled connection. Rows that change
  mid-export are read as they are when their page is reached.

  `callback` gets the accumulator and a row of `export_csv_header/0` columns, and
  returns `{:ok, acc}` to continue or `{:error, term()}` to stop. `:page_size`
  sets the rows read per query (default #{@export_page_size}).
  """
  @spec export_reducer(ScriptRunner.t(), acc, (acc, [String.t()] -> {:ok, acc} | {:error, term()}), keyword()) ::
          {:ok, acc}
        when acc: term()
  def export_reducer(%ScriptRunner{id: id}, acc, callback, opts \\ []) do
    page_size = Keyword.get(opts, :page_size, @export_page_size)

    {:ok, export_pages(id, nil, page_size, acc, callback)}
  end

  defp export_pages(runner_id, after_key, page_size, acc, callback) do
    rows = export_page(runner_id, after_key, page_size)

    case reduce_export_rows(rows, acc, callback) do
      {:halt, acc} ->
        acc

      # A short page is the last one.
      {:cont, acc} when length(rows) < page_size ->
        acc

      {:cont, acc} ->
        last = List.last(rows)

        export_pages(runner_id, {last.identifier, last.id}, page_size, acc, callback)
    end
  end

  defp reduce_export_rows(rows, acc, callback) do
    Enum.reduce_while(rows, {:cont, acc}, fn row, {:cont, acc} ->
      case callback.(acc, export_csv_line(row)) do
        {:ok, acc} -> {:cont, {:cont, acc}}
        {:error, _reason} -> {:halt, {:halt, acc}}
      end
    end)
  end

  # `srd.id` breaks ties, since identifiers aren't unique here (a soft-deleted
  # device can share one), so no row is skipped or repeated between pages.
  defp export_page(runner_id, after_key, page_size) do
    ScriptRunnerDevice
    |> where([srd], srd.script_runner_id == ^runner_id)
    |> join(:inner, [srd], d in assoc(srd, :device), as: :device)
    |> after_export_key(after_key)
    |> order_by([srd, device: d], asc: d.identifier, asc: srd.id)
    |> limit(^page_size)
    |> select([srd, device: d], %{
      id: srd.id,
      identifier: d.identifier,
      status: srd.status,
      finished_at: srd.finished_at,
      output: srd.output
    })
    |> Repo.all()
  end

  defp after_export_key(query, nil), do: query

  defp after_export_key(query, {identifier, id}) do
    where(query, [srd, device: d], fragment("(?, ?) > (?, ?)", d.identifier, srd.id, ^identifier, ^id))
  end

  # Missing values become empty cells, not "nil".
  defp export_csv_line(result) do
    [
      result.identifier,
      to_string(result.status),
      if(result.finished_at, do: DateTime.to_iso8601(result.finished_at), else: ""),
      result.output || ""
    ]
  end

  @doc """
  A run's device results, paginated, filtered and sorted.

  `output` is left out (always `nil`); read one row's with `device_output/2`.
  `output_preview` holds the first line, cut at 200 characters.

  Not routed through `NervesHub.Filtering`, which scopes by `product_id`, a column
  this table doesn't have.
  """
  @spec filter_devices(ScriptRunner.t(), map()) :: {[ScriptRunnerDevice.t()], Flop.Meta.t()}
  def filter_devices(%ScriptRunner{id: id}, opts \\ %{}) do
    pagination = Map.get(opts, :pagination, %{})

    flop = %Flop{
      page: Map.get(pagination, :page, 1),
      page_size: Map.get(pagination, :page_size, 25)
    }

    ScriptRunnerDevice
    |> where([srd], srd.script_runner_id == ^id)
    |> join(:inner, [srd], d in assoc(srd, :device), as: :device)
    |> select([srd], struct(srd, ^ScriptRunnerDevice.fields_without_output()))
    |> select_merge([srd], %{output_preview: fragment("left(split_part(?, chr(10), 1), 200)", srd.output)})
    |> preload([device: d], device: d)
    |> ScriptRunnerDeviceFiltering.build_filters(Map.get(opts, :filters, %{}))
    |> ScriptRunnerDeviceFiltering.sort(Map.get(opts, :sort, {:asc, :identifier}))
    |> Flop.run(flop)
  end

  @doc """
  How many of a run's devices are at each status.
  """
  @spec status_counts(ScriptRunner.t()) :: %{ScriptRunnerDevice.status() => non_neg_integer()}
  def status_counts(%ScriptRunner{id: id}) do
    ScriptRunnerDevice
    |> where([srd], srd.script_runner_id == ^id)
    |> group_by([srd], srd.status)
    |> select([srd], {srd.status, count(srd.id)})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Claim up to `limit` pending devices: set them `:running` and return their
  device ids, in one statement, so two dispatchers can't claim the same device.
  """
  @spec claim_pending_devices(integer(), pos_integer()) :: [integer()]
  def claim_pending_devices(_runner_id, limit) when limit <= 0, do: []

  def claim_pending_devices(runner_id, limit) do
    claimable =
      ScriptRunnerDevice
      |> where([srd], srd.script_runner_id == ^runner_id and srd.status == :pending)
      |> order_by([srd], asc: srd.id)
      |> limit(^limit)
      |> lock("FOR UPDATE SKIP LOCKED")
      |> select([srd], srd.id)

    {_count, device_ids} =
      ScriptRunnerDevice
      |> where([srd], srd.id in subquery(claimable))
      |> select([srd], srd.device_id)
      |> Repo.update_all(set: [status: :running, started_at: DateTime.utc_now(), updated_at: naive_now()])

    device_ids || []
  end

  @doc """
  How many of a run's devices are `:pending` and `:running`, in one query.
  """
  @spec unfinished_device_counts(integer()) :: %{pending: non_neg_integer(), running: non_neg_integer()}
  def unfinished_device_counts(runner_id) do
    ScriptRunnerDevice
    |> where([srd], srd.script_runner_id == ^runner_id)
    |> select([srd], %{
      pending: filter(count(), srd.status == :pending),
      running: filter(count(), srd.status == :running)
    })
    |> Repo.one()
  end

  @doc """
  The divisors for a run's share of the ceiling, in one query.

  `:products` is how many products have a `:pending` or `:running` run, and
  `:product_runs` how many such runs `product_id` has. Each is at least 1. A run
  not yet dispatched still counts.
  """
  @spec active_run_counts(integer()) :: %{products: pos_integer(), product_runs: pos_integer()}
  def active_run_counts(product_id) do
    %{products: products, product_runs: product_runs} =
      ScriptRunner
      |> where([sr], sr.status in [:pending, :running])
      |> select([sr], %{
        products: count(sr.product_id, :distinct),
        product_runs: filter(count(), sr.product_id == ^product_id)
      })
      |> Repo.one()

    %{products: max(products, 1), product_runs: max(product_runs, 1)}
  end

  @doc """
  Give a new dispatch job to every unfinished run without a live one. Returns how
  many.

  A run's dispatch job is inserted once and keeps itself alive by snoozing. If it
  is discarded (attempts exhausted, or Lifeline rescuing an exhausted job), the
  run stalls. It also still counts in `active_run_counts/1`, shrinking other
  runs' shares.

  `Oban.insert_all/1` skips the worker's `unique` check, so a run that gains a
  dispatcher between the query and the insert would get two. Nothing else inserts
  dispatchers for existing runs, and the cron job is unique.
  """
  @spec requeue_stranded_runs() :: non_neg_integer()
  def requeue_stranded_runs() do
    stranded =
      ScriptRunner
      |> where([sr], sr.status in [:pending, :running])
      |> where([sr], sr.id not in subquery(paced_run_ids()))
      |> select([sr], sr.id)
      |> Repo.all()

    jobs = Enum.map(stranded, &ScriptRunnerDispatch.new(%{script_runner_id: &1}))

    _ = Oban.insert_all(jobs)

    length(stranded)
  end

  # Runs that still have a dispatch job that can run.
  defp paced_run_ids() do
    from(j in "oban_jobs",
      where: j.worker == ^@dispatch_worker,
      where: j.state in ^@live_job_states,
      select: type(fragment("(? ->> 'script_runner_id')::bigint", j.args), :integer)
    )
  end

  @doc """
  Record that a run has begun.
  """
  @spec mark_running(ScriptRunner.t()) :: {:ok, ScriptRunner.t()} | {:error, Changeset.t()}
  def mark_running(%ScriptRunner{} = runner) do
    runner
    |> ScriptRunner.running_changeset()
    |> Repo.update()
  end

  @doc """
  Record that a run is `:completed`.
  """
  @spec mark_finished(ScriptRunner.t()) :: {:ok, ScriptRunner.t()} | {:error, Changeset.t()}
  def mark_finished(%ScriptRunner{} = runner) do
    runner
    |> ScriptRunner.finished_changeset()
    |> Repo.update()
  end

  @doc """
  Record one device's outcome. `output` is sanitized and capped first.
  """
  @spec record_device_result(integer(), integer(), ScriptRunnerDevice.status(), String.t() | nil) ::
          non_neg_integer()
  def record_device_result(runner_id, device_id, status, output \\ nil) do
    {count, nil} =
      ScriptRunnerDevice
      |> where([srd], srd.script_runner_id == ^runner_id and srd.device_id == ^device_id)
      |> Repo.update_all(
        set: [
          status: status,
          output: sanitize_output(output),
          finished_at: DateTime.utc_now(),
          updated_at: naive_now()
        ]
      )

    count
  end

  @doc """
  Mark claimed (`:running`) devices `:offline` in one statement. Returns how many.

  Lets the dispatcher settle offline devices without a job each.
  """
  @spec record_offline_devices(integer(), [integer()]) :: non_neg_integer()
  def record_offline_devices(_runner_id, []), do: 0

  def record_offline_devices(runner_id, device_ids) do
    {count, nil} =
      ScriptRunnerDevice
      |> where([srd], srd.script_runner_id == ^runner_id and srd.device_id in ^device_ids)
      |> where([srd], srd.status == :running)
      |> Repo.update_all(set: [status: :offline, output: nil, finished_at: DateTime.utc_now(), updated_at: naive_now()])

    count
  end

  # Devices can send any bytes. Postgres `text` rejects invalid UTF-8 and NUL,
  # and a failed write would lose the answer (the row ends up `:abandoned`).
  # Capped because nothing limits a device's frame size.
  defp sanitize_output(nil), do: nil

  defp sanitize_output(output) when is_binary(output) do
    output
    |> String.replace_invalid()
    |> String.replace(<<0>>, "")
    |> truncate_output()
  end

  defp truncate_output(output) when byte_size(output) <= @max_output_bytes, do: output

  defp truncate_output(output) do
    kept = output |> binary_part(0, @max_output_bytes) |> drop_partial_codepoint()

    kept <> "\n" <> @truncated_marker
  end

  # The byte cut can split a character; trims at most three bytes.
  defp drop_partial_codepoint(binary) do
    if String.valid?(binary) do
      binary
    else
      drop_partial_codepoint(binary_part(binary, 0, byte_size(binary) - 1))
    end
  end

  @doc """
  The most output kept per device, in bytes. Longer output is truncated with a
  note.
  """
  @spec max_output_bytes() :: 32_768
  def max_output_bytes(), do: @max_output_bytes

  @doc """
  One device result's output. An id from another run returns `nil`.
  """
  @spec device_output(ScriptRunner.t(), integer()) :: String.t() | nil
  def device_output(%ScriptRunner{id: runner_id}, result_id) do
    ScriptRunnerDevice
    |> where([srd], srd.id == ^result_id and srd.script_runner_id == ^runner_id)
    |> select([srd], srd.output)
    |> Repo.one()
  end

  @doc """
  Clear output from results that finished more than `retain_for` ms ago, at most
  `limit` rows. Returns how many.

  Output can contain secrets, so it is kept only briefly. The row stays, with
  `output_expired_at` set.
  """
  @spec expire_output(pos_integer(), pos_integer()) :: non_neg_integer()
  def expire_output(retain_for, limit) do
    now = DateTime.utc_now()
    cutoff = DateTime.add(now, -retain_for, :millisecond)

    expired =
      ScriptRunnerDevice
      |> where([srd], not is_nil(srd.output) and srd.finished_at < ^cutoff)
      |> limit(^limit)
      |> select([srd], srd.id)

    {count, nil} =
      ScriptRunnerDevice
      |> where([srd], srd.id in subquery(expired))
      |> Repo.update_all(set: [output: nil, output_expired_at: now, updated_at: naive_now()])

    count
  end

  # For `updated_at`: `update_all` doesn't cast, and `timestamps()` is naive.
  defp naive_now(), do: NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)

  @doc """
  Which of `device_ids` may be sent the run's script now, in one query.

  Those connected, not deleted, and still in the run's product: targets are
  fixed at creation, so a device moved to another product since must not run
  it. A device with no connection row counts as offline.
  """
  @spec sendable_device_ids(integer(), [integer()]) :: [integer()]
  def sendable_device_ids(_runner_id, []), do: []

  def sendable_device_ids(runner_id, device_ids) do
    Device
    |> where([d], d.id in ^device_ids and is_nil(d.deleted_at))
    |> join(:inner, [d], sr in ScriptRunner, on: sr.id == ^runner_id and sr.product_id == d.product_id)
    |> join(:left, [d], dc in assoc(d, :latest_connection), as: :latest_connection)
    |> where([latest_connection: dc], dc.status == :connected)
    |> select([d], d.id)
    |> Repo.all()
  end

  @doc """
  Deliver `{:script_runner, event, payload}` for a run to the calling process
  until it exits. See `NervesHub.ScriptRunners.PubSub`.
  """
  @spec subscribe(ScriptRunner.t() | integer()) :: :ok
  def subscribe(%ScriptRunner{id: id}), do: subscribe(id)
  def subscribe(id) when is_integer(id), do: PubSub.subscribe(id)

  @doc """
  Tell a run's subscribers what changed. Subscribers decide what to reload.
  """
  @spec broadcast_progress(integer(), atom(), map()) :: :ok
  def broadcast_progress(runner_id, event, payload \\ %{}) do
    PubSub.broadcast(runner_id, event, payload)
  end

  @doc """
  Set `sent_at` just before the script is sent, so `release_stale_devices/2`
  knows whether it may have run.

  Returns `0` if the row is no longer `:running` (its run was deleted); the
  script must not be sent.
  """
  @spec mark_sent(integer(), integer()) :: non_neg_integer()
  def mark_sent(runner_id, device_id) do
    {count, nil} =
      ScriptRunnerDevice
      |> where([srd], srd.script_runner_id == ^runner_id and srd.device_id == ^device_id)
      |> where([srd], srd.status == :running)
      |> Repo.update_all(set: [sent_at: DateTime.utc_now(), updated_at: naive_now()])

    count
  end

  @doc """
  Settle devices stuck at `:running` because their job ended without recording
  an outcome (it raised, or its node died). Otherwise the run never completes.

    * not sent (`sent_at` is nil) -- back to `:pending`, to dispatch again
    * sent -- `:abandoned`. The script may have run, and is never sent twice.

  A row is touched only if it was claimed more than `older_than` ago (default 5
  min, well past a device job's ~31s) *and* no live job remains for it, since a
  job can wait in a busy or paused queue for longer than that. An orphaned
  executing job counts as live until Lifeline discards it after `rescue_after`.
  """
  @spec release_stale_devices(integer(), pos_integer()) :: %{
          released: non_neg_integer(),
          abandoned: non_neg_integer()
        }
  def release_stale_devices(runner_id, older_than \\ to_timeout(minute: 5)) do
    cutoff = DateTime.add(DateTime.utc_now(), -older_than, :millisecond)

    stale =
      ScriptRunnerDevice
      |> where([srd], srd.script_runner_id == ^runner_id and srd.status == :running)
      |> where([srd], srd.started_at < ^cutoff)
      |> where([srd], srd.device_id not in subquery(live_job_device_ids(runner_id)))

    {:ok, counts} =
      Repo.transact(fn ->
        {released, nil} =
          stale
          |> where([srd], is_nil(srd.sent_at))
          |> Repo.update_all(set: [status: :pending, started_at: nil, updated_at: naive_now()])

        {abandoned, nil} =
          stale
          |> where([srd], not is_nil(srd.sent_at))
          |> Repo.update_all(set: [status: :abandoned, finished_at: DateTime.utc_now(), updated_at: naive_now()])

        {:ok, %{released: released, abandoned: abandoned}}
      end)

    counts
  end

  # Devices of this run that still have a job that can run.
  defp live_job_device_ids(runner_id) do
    from(j in "oban_jobs",
      where: j.worker == ^@device_worker,
      where: j.state in ^@live_job_states,
      where: fragment("(? ->> 'script_runner_id')::bigint = ?", j.args, ^runner_id),
      select: type(fragment("(? ->> 'device_id')::bigint", j.args), :integer)
    )
  end
end

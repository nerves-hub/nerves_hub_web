defmodule NervesHub.ScriptRunners do
  @moduledoc """
  Running one script across many of a product's devices, and what each of them
  said.

  A run is created with its whole target set resolved up front: every matching
  device gets a `ScriptRunnerDevice` row at `:pending`, and Oban works through
  them. `NervesHub.Workers.ScriptRunnerDispatch` paces each run, and
  `NervesHub.Workers.ScriptRunnerDevice` runs the script on one device.

  Because the queue is rows in Postgres rather than state in a process, a run
  survives the node that started it: another web node picks up what is left.

  There is deliberately no function here that updates a run's `text` — a run is a
  record of what ran. See `NervesHub.ScriptRunners.ScriptRunner`.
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

  # One statement per chunk, so a run targeting a whole fleet does not build a
  # single multi-megabyte insert.
  @insert_chunk_size 5_000

  # Matched against `oban_jobs.worker`, which stores the worker as a string.
  @device_worker "NervesHub.Workers.ScriptRunnerDevice"
  @dispatch_worker "NervesHub.Workers.ScriptRunnerDispatch"

  # A job in one of these states can still run its device. Anything else --
  # `completed`, `discarded`, `cancelled` -- never will, so the device's row is
  # free to be released. See `release_stale_devices/2`.
  @live_job_states ~w(available scheduled executing retryable)

  # Per device. Far more than a diagnostic script prints, and small enough that a
  # run across a whole fleet stays a reasonable size: 50,000 devices at the cap
  # is about 1.6GB, against unbounded without one.
  @max_output_bytes 32_768
  @truncated_marker "[output truncated at 32 KB]"

  # Rows per export query. At the output cap this is at most about 16MB held at
  # once, and a run of 50,000 devices is a hundred queries.
  @export_page_size 500

  @doc """
  Create a run and queue its first pacing job.

  Resolves the filter to a device set and records a row per device, all in one
  transaction with the dispatch job that starts working through them. Returns the
  run, plus any identifiers the filter asked for that matched no device.
  """
  @spec create(Scope.t(), User.t(), map()) ::
          {:ok, ScriptRunner.t(), [String.t()]} | {:error, Changeset.t()} | {:error, :no_devices}
  def create(%Scope{product: %Product{} = product}, user, params) do
    create(product, user, params)
  end

  @spec create(Product.t(), User.t(), map()) ::
          {:ok, ScriptRunner.t(), [String.t()]} | {:error, Changeset.t()} | {:error, :no_devices}
  def create(%Product{} = product, user, params) do
    product
    |> ScriptRunner.create_changeset(user, params)
    |> create_from(product, user)
  end

  # Shared by `create/3` and `rerun/3`, which differ only in the changeset: a
  # rerun's also records the run it came from.
  defp create_from(changeset, product, user) do
    with {:ok, runner} <- Changeset.apply_action(changeset, :insert),
         {device_ids, unmatched} = resolve_targets(product, runner.filter_type, runner.filter),
         :ok <- ensure_targets(device_ids) do
      insert(changeset, product, user, device_ids, unmatched)
    end
  end

  defp ensure_targets([]), do: {:error, :no_devices}
  defp ensure_targets(_device_ids), do: :ok

  # The device rows and the job that works through them are inserted together: a
  # run whose devices were recorded but whose dispatch job was not would sit at
  # `:pending` with nothing coming for it.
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
    # `timestamps()` on this table is `:naive_datetime`, the repo's default, and
    # `insert_all` validates types rather than casting them -- a `DateTime` here
    # is rejected outright. The status timestamps are `:utc_datetime_usec` and are
    # set later, through `update_all`.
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
  The devices a filter selects, and the identifiers it named that matched none.

  Only the identifier filter can name something that does not exist, so the
  second element is always empty for the others.
  """
  @spec resolve_targets(Product.t(), ScriptRunner.filter_type(), map()) :: {[integer()], [String.t()]}
  def resolve_targets(%Product{} = product, :identifiers, filter) do
    # Already split by the changeset, so this is a plain list by the time a run
    # exists.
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
  How many devices a filter selects right now, how many of them are connected,
  and which named identifiers match no device.

  For the form to show before a run is created, so it counts in the database
  rather than loading the device set: a filter can select a whole fleet, and the
  form asks again on every change.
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

  # A soft-deleted device is not a device anyone means to run a script on.
  defp targetable_devices(product) do
    Device
    |> where([d], d.product_id == ^product.id)
    |> where([d], is_nil(d.deleted_at))
  end

  # The same array operators deployment group conditions match on, rather than
  # the device filters' trigram ILIKE -- targeting has to mean the tag, not a
  # substring of one.
  #
  # Both operators are matched explicitly, with nothing to fall through to: the
  # changeset requires one to have been chosen, so anything else here is a run
  # that got past that, and quietly picking one would send a script to a fleet
  # nobody selected.
  #
  # "Allow any": the device carries at least one of the tags.
  defp where_matching_tags(query, tags, :or) do
    where(query, [d], fragment("?::text[] && tags::text[]", ^tags))
  end

  # "Require all": the device carries every one of them.
  defp where_matching_tags(query, tags, :and) do
    where(query, [d], fragment("?::text[] <@ tags::text[]", ^tags))
  end

  @doc """
  Start a new run with an existing run's settings.

  A rerun is a new run, not a second attempt at an old one: the original row stays
  exactly as it was. The filter is re-resolved, so the new run targets whatever
  matches now rather than the device set the original recorded -- see
  `rerun_preview/2`, which shows that difference before anything is created.

  The new run is named after the original with a `copy N` suffix, and its
  description says which run it came from. Names are unique per product, so losing
  a race for one is retried against the names that exist by then.

  Only a `:completed` run can be rerun; anything else is `{:error, :not_completed}`.
  A run still going would otherwise have a copy sent to the same devices while
  its own scripts are still arriving. Checked on the run passed in: `:completed`
  is final, so a run that says so really is finished, while one read before it
  finished is refused until it is read again.
  """
  @spec rerun(Scope.t() | Product.t(), User.t(), ScriptRunner.t()) ::
          {:ok, ScriptRunner.t(), [String.t()]}
          | {:error, Changeset.t()}
          | {:error, :no_devices}
          | {:error, :not_completed}
  def rerun(%Scope{product: product}, user, runner), do: rerun(product, user, runner)

  def rerun(%Product{}, _user, %ScriptRunner{status: status}) when status != :completed do
    {:error, :not_completed}
  end

  def rerun(%Product{} = product, user, %ScriptRunner{} = runner) do
    case create_rerun(product, user, runner) do
      # Two reruns of the same run at once both read the same free suffix, and one
      # of them gets there first. Retried once, against the names that exist by
      # then; a second loss is reported rather than looped on.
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

  @doc """
  The name a rerun of this run would take: `"<name> copy <n>"`.

  `n` is the lowest number not already used in the product, so reruns of the same
  run read `copy 1`, `copy 2`, `copy 3`. An existing `copy N` suffix is replaced
  rather than added to -- rerunning "Reboot copy 1" gives "Reboot copy 2", not
  "Reboot copy 1 copy 1", so the base name stays put however many times a rerun is
  itself rerun.
  """
  @spec copy_name(Product.t(), String.t()) :: String.t()
  def copy_name(%Product{} = product, name) when is_binary(name) do
    base = base_name(name)
    taken = MapSet.new(names_starting_with(product, base))

    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(&"#{base} copy #{&1}")
    |> Enum.find(&(!MapSet.member?(taken, &1)))
  end

  # A trailing " copy <n>" is this scheme's own suffix, so it is stripped back to
  # the name the operator gave rather than treated as part of it.
  defp base_name(name), do: String.replace(name, ~r/ copy \d+$/, "")

  # Only the names that could collide with a `copy N` of this base, rather than
  # every name in the product.
  defp names_starting_with(product, base) do
    pattern = "#{escape_like(base)} copy %"

    ScriptRunner
    |> where([sr], sr.product_id == ^product.id)
    |> where([sr], like(sr.name, ^pattern))
    |> select([sr], sr.name)
    |> Repo.all()
  end

  # The base name is operator-supplied and can hold `%` or `_`, which would
  # otherwise be wildcards in the LIKE above.
  defp escape_like(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  @doc """
  What a rerun of this run would target, against what the original did.

  Deliberately a preview rather than part of `rerun/3`: the fleet moves between
  runs, so the operator is shown the new target set -- and, for deployment groups,
  which groups are still there and how many devices each holds -- before a run is
  created from it.

  Returns the original's recorded `device_count` alongside the count the filter
  resolves to now, plus the per-filter detail the modal shows:

    * `:identifiers` - `:unmatched_identifiers`, the ones naming no device now
    * `:deployment_groups` - `:deployment_groups`, one entry per stored id, each
      with the group's name and device count, or `missing?: true` for a group that
      has since been deleted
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

  # One entry per stored id, in the order the groups are named, so a group deleted
  # since the run is reported as missing rather than silently dropped -- its devices
  # are part of the difference in the totals either way.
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

  # Counted the same way the run's targets are resolved, so the per-group numbers
  # add up to the new total.
  defp device_counts_by_deployment_group(product, ids) do
    product
    |> targetable_devices()
    |> where([d], d.deployment_id in ^ids)
    |> group_by([d], d.deployment_id)
    |> select([d], {d.deployment_id, count(d.id)})
    |> Repo.all()
    |> Map.new()
  end

  # The settings a rerun copies: everything about what ran and who it ran on, under
  # a new name, with a note of where it came from. Statuses, timestamps and counts
  # are the new run's own to record.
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

  # The note goes below whatever the original said rather than replacing it: the
  # original's description is as relevant to the copy as its code is. A run with no
  # description gets the note on its own.
  defp copied_from_description(%ScriptRunner{description: nil} = runner) do
    "copied from #{runner.name}"
  end

  defp copied_from_description(%ScriptRunner{description: ""} = runner) do
    "copied from #{runner.name}"
  end

  defp copied_from_description(%ScriptRunner{} = runner) do
    "#{runner.description}\ncopied from #{runner.name}"
  end

  @doc """
  A product's runs, paginated and filtered for the listing page.

  Sorted newest first unless asked otherwise: the most recent run is nearly always
  what someone came to look at.
  """
  @spec filter(Scope.t() | Product.t(), map()) :: {[ScriptRunner.t()], Flop.Meta.t()}
  def filter(scope_or_product, opts \\ %{})

  def filter(%Scope{product: product}, opts), do: filter(product, opts)

  def filter(%Product{} = product, opts) do
    opts = Map.put_new(opts, :sort, {:desc, :inserted_at})

    # Named for the outcome filter's subquery, which reaches back to the run.
    from(sr in ScriptRunner, as: :script_runner)
    |> CommonFiltering.filter(product, opts)
  end

  @doc """
  How many of a product's runs each of the listing's outcome chips would show,
  given the same search: `:all`, `:running`, `:problems` and `:completed`.

  One query, for the chips' counts. `:problems` overlaps the other two, so the
  three do not add up to `:all`. See `ScriptRunnerFiltering`.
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
  `status_counts/1` for several runs at once, keyed by run id: one grouped query
  for a page of the listing. A run with no device rows is left out.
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
  Update a run's description.

  The only part of a run that can be changed after it is created: see
  `NervesHub.ScriptRunners.ScriptRunner`.
  """
  @spec update_description(ScriptRunner.t(), String.t() | nil) ::
          {:ok, ScriptRunner.t()} | {:error, Changeset.t()}
  def update_description(%ScriptRunner{} = runner, description) do
    runner
    |> ScriptRunner.description_changeset(%{description: description})
    |> Repo.update()
  end

  @doc """
  Delete a run and everything recorded for its devices.

  The device rows go with it, cascaded by the foreign key rather than deleted here
  -- a run can be tens of thousands of devices wide, and the database does that in
  one statement.

  The run's device jobs are cancelled in the same transaction, so none of them is
  left queued for a run that is gone. A job that started anyway finds no script
  to read and no row to mark sent, and stops without sending (see
  `NervesHub.Workers.ScriptRunnerDevice`). One already executing is killed by the
  cancel too, though its script may already be on the device.

  Any dispatch job still queued for the run finds nothing to work on and stops;
  see `NervesHub.Workers.ScriptRunnerDispatch`.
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

  # Every device job for one run, whatever its state; `Oban.cancel_all_jobs/1`
  # skips the ones already finished.
  defp device_jobs(runner_id) do
    from(j in Oban.Job,
      where: j.worker == ^@device_worker,
      where: fragment("(? ->> 'script_runner_id')::bigint = ?", j.args, ^runner_id)
    )
  end

  @doc """
  Fetch a run within a product's scope, with who created it and the run it is a
  rerun of.

  `rerun_of` is `nil` for a run started from the form, and for a rerun whose
  original has since been deleted. A rerun is always made in its original's
  product, so the preload stays inside the scope.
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
  The script a run sends to its devices, or `nil` if the run no longer exists.

  Read by each device job rather than carried in its args: `oban_jobs` has a
  unique btree index over `args`, which caps them at 2704 bytes.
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
  Feed one run's device results through `callback`, a row at a time.

  Read a page at a time rather than loaded: a run can be tens of thousands of
  devices wide, and every device's output is in here. Ordered by identifier, the
  same as the table on the run's page.

  Each page is its own short query, picking up after the last row of the one
  before (keyset pagination), with no transaction or cursor held between them.
  `callback` is typically writing to a client's socket, which goes only as fast
  as the client reads. Holding one query open across the whole export would keep
  a pooled connection for as long as the download took, and a checkout timeout
  would cut a slow download off partway. Rows a device finishes mid-export are
  read with whatever status they have when their page is reached.

  `callback` is given the accumulator and one row of `export_csv_header/0` columns,
  and returns `{:ok, acc}` to continue or `{:error, term()}` to stop.

  ## Options

    * `:page_size` - rows read per query. Defaults to #{@export_page_size}.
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

  # Ordered by identifier with the row's own id as a tiebreak, so the key is
  # unique and no row is skipped or repeated between pages: identifiers are
  # only unique within an organization, and a soft-deleted device can still
  # share one.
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

  # Every column a string, and a missing value an empty cell rather than the word
  # "nil": a device that never answered has no finished time and no output.
  defp export_csv_line(result) do
    [
      result.identifier,
      to_string(result.status),
      if(result.finished_at, do: DateTime.to_iso8601(result.finished_at), else: ""),
      result.output || ""
    ]
  end

  @doc """
  One run's device results, paginated, searchable by identifier and sortable.

  The rows come back without their `output`, which is `nil` on every one: a page
  can be a hundred rows of up to `max_output_bytes/0` each, and only the row
  someone opens is shown. Read that one with `device_output/2`. Each row has
  `output_preview` instead: the first line of its output, cut at 200 characters.

  Not routed through `NervesHub.Filtering` like the other listings: that helper
  scopes every query with `product_id`, which `script_runner_devices` does not
  have. The run is the scope here, and the run itself was already fetched within
  the product's scope.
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
    # The first line, capped, rather than the output: enough to tell devices'
    # answers apart in a table, without reading up to a page of 32 KB values.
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
  Claim up to `limit` of a run's pending devices for dispatch.

  Flips the rows to `:running` and returns their device ids in one statement, so
  two dispatch jobs for the same run — a retry racing the original, say — cannot
  both take the same device. Returns `[]` when there is nothing left to claim.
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
  How many devices a run still has to work through or is waiting on.
  """
  @spec unfinished_device_count(integer()) :: non_neg_integer()
  def unfinished_device_count(runner_id) do
    ScriptRunnerDevice
    |> where([srd], srd.script_runner_id == ^runner_id)
    |> where([srd], srd.status in [:pending, :running])
    |> Repo.aggregate(:count)
  end

  @doc """
  How many of a run's devices are still waiting to be dispatched.
  """
  @spec pending_device_count(integer()) :: non_neg_integer()
  def pending_device_count(runner_id) do
    ScriptRunnerDevice
    |> where([srd], srd.script_runner_id == ^runner_id and srd.status == :pending)
    |> Repo.aggregate(:count)
  end

  @doc """
  How many runs are being worked through right now.

  What the per-run share is divided by. Counts runs rather than jobs, so a run
  that has been created but not yet dispatched still takes its slice — otherwise
  the run that got there first would keep the whole budget until it finished.
  """
  @spec active_run_count() :: pos_integer()
  def active_run_count() do
    count =
      ScriptRunner
      |> where([sr], sr.status in [:pending, :running])
      |> Repo.aggregate(:count)

    max(count, 1)
  end

  @doc """
  Give a new dispatch job to any run that has lost its pacer.

  A run's pacer is inserted once, inside the transaction that creates the run, and
  `NervesHub.Workers.ScriptRunnerDispatch` keeps itself alive by snoozing. Nothing
  re-creates it: if that job is discarded — five failed attempts, or `Oban.Lifeline`
  (the `lifeline:` setting in the Oban config) rescuing an attempt-exhausted job —
  the run stops being worked through entirely.

  Left alone it does not merely stall. An unfinished run keeps counting towards
  `active_run_count/0`, which is what every other run's share of the ceiling is
  divided by, so one stranded run halves the throughput of every run after it and
  a handful of them throttle the whole fleet.

  Returns how many runs were given a new pacer. Which runs need one is asked of
  the database rather than inferred from what `Oban.insert/1` gives back, so the
  count means what it says.

  The jobs go in through `Oban.insert_all/1`, which does not apply the dispatch
  worker's `unique` option on the basic engine. Nothing here stops a duplicate if
  a run gains a pacer between the query and the insert. Nothing is expected to:
  a run's only other pacer is inserted with the run itself, and this function's
  cron job is unique, so two of these never run at once.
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

  # The runs that still have a pacer able to run. Queried the same way, and for
  # the same reason, as `live_job_device_ids/1`.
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
  Record that every one of a run's devices reached a terminal status.
  """
  @spec mark_finished(ScriptRunner.t()) :: {:ok, ScriptRunner.t()} | {:error, Changeset.t()}
  def mark_finished(%ScriptRunner{} = runner) do
    runner
    |> ScriptRunner.finished_changeset()
    |> Repo.update()
  end

  @doc """
  Record what one device did with a run's script.

  `output` is whatever the device sent back, and is made storable first: see
  `sanitize_output/1`.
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
  Record a batch of a run's claimed devices as `:offline`, in one statement.

  For the dispatcher, which checks a whole claim's connections at once and
  settles the offline ones itself rather than queueing a job per device only to
  record that nothing was sent. Nothing was sent, so there is no output.

  Only rows still `:running` are touched, which is what a claim leaves them at.
  Returns how many rows were recorded.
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

  # Output is the device's to choose, and a msgpack client can send any bytes at
  # all. PostgreSQL refuses a `text` value holding invalid UTF-8 or a NUL byte,
  # and the write failing here crashes the device job -- which leaves the row at
  # `:running` until `release_stale_devices/2` marks it `:abandoned`, losing an
  # answer the device did send. Scrubbed the same way as
  # `NervesHub.Integrations` scrubs event payloads.
  #
  # Capped too: nothing limits the size of a device's websocket frame, and a run
  # stores one of these for every device it targets.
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

  # The byte cut can land inside a multi-byte character. At most three bytes of
  # one are left behind, so this loops at most three times.
  defp drop_partial_codepoint(binary) do
    if String.valid?(binary) do
      binary
    else
      drop_partial_codepoint(binary_part(binary, 0, byte_size(binary) - 1))
    end
  end

  @doc """
  The most output kept for one device, in bytes. Anything past it is dropped and
  replaced by a note saying so.
  """
  @spec max_output_bytes() :: 32_768
  def max_output_bytes(), do: @max_output_bytes

  @doc """
  One device result's output, for the row someone opened on a run's page.

  The page lists rows without their output (see `filter_devices/2`), so it is
  read here, one row at a time. Scoped to the run, so an id from another run
  reads as nothing.
  """
  @spec device_output(ScriptRunner.t(), integer()) :: String.t() | nil
  def device_output(%ScriptRunner{id: runner_id}, result_id) do
    ScriptRunnerDevice
    |> where([srd], srd.id == ^result_id and srd.script_runner_id == ^runner_id)
    |> select([srd], srd.output)
    |> Repo.one()
  end

  @doc """
  Clear the output of device results that finished more than `retain_for`
  milliseconds ago, at most `limit` rows per call.

  Output is whatever a script printed, which routinely includes secrets, and the
  console's contents are never stored at all (see
  `NervesHub.Devices.DeviceMessages`). So it is kept only as long as it is
  likely to be read. The rest of the row stays: which devices a run targeted and
  how each one ended is a record of what ran, and `output_expired_at` says the
  output was there and has gone, rather than never sent.

  Returns how many rows were cleared.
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

  # `timestamps()` here is the repo default `:naive_datetime`, and `update_all`
  # does not cast. The status timestamps are `:utc_datetime_usec` and take a
  # `DateTime` as normal.
  defp naive_now(), do: NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)

  @doc """
  Which of `device_ids` are connected right now.

  One query rather than `NervesHub.Tracker.online?/1` per device: a dispatch
  batch is hundreds of devices wide. A device with no connection row has never
  connected, so it is offline.
  """
  @spec connected_device_ids([integer()]) :: [integer()]
  def connected_device_ids([]), do: []

  def connected_device_ids(device_ids) do
    Device
    |> where([d], d.id in ^device_ids)
    |> join(:left, [d], dc in assoc(d, :latest_connection), as: :latest_connection)
    |> where([latest_connection: dc], dc.status == :connected)
    |> select([d], d.id)
    |> Repo.all()
  end

  @doc """
  Watch a run's progress.

  Delivers `{:script_runner, event, payload}` to the calling process until it
  dies. See `NervesHub.ScriptRunners.PubSub` for why this is a `:group` topic
  rather than a `Phoenix.PubSub` one.
  """
  @spec subscribe(ScriptRunner.t() | integer()) :: :ok
  def subscribe(%ScriptRunner{id: id}), do: subscribe(id)
  def subscribe(id) when is_integer(id), do: PubSub.subscribe(id)

  @doc """
  Tell subscribers a run moved on.

  Carries only what changed, so a subscriber decides for itself whether to reload
  the results — a run can be tens of thousands of devices wide.
  """
  @spec broadcast_progress(integer(), atom(), map()) :: :ok
  def broadcast_progress(runner_id, event, payload \\ %{}) do
    PubSub.broadcast(runner_id, event, payload)
  end

  @doc """
  Record that a device's script is about to be handed to it.

  Called by the device job immediately before the script is sent, so a row whose
  job later ends without an outcome says whether the script may have run there.
  See `release_stale_devices/2`, which re-sends only when it cannot have.

  Returns `0` when the row is no longer `:running` -- its run has been deleted --
  and the script must not be sent.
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
  Settle a run's stuck devices: back in the queue if their script was never sent,
  `:abandoned` if it was.

  A device is left at `:running` when its job ends without recording an answer:
  the job raised, or the node executing it died. Nothing else recovers that row:
  the device worker is `max_attempts: 1`, so Oban does not retry it, and
  `Oban.Lifeline` (the `lifeline:` setting in the Oban config) marks an
  attempt-exhausted job `discarded` rather than making it available again. A
  `:running` row counts towards `unfinished_device_count/1`, so until it leaves
  `:running` the run never reaches `:completed`.

  Which way it leaves depends on `sent_at` (see `mark_sent/2`):

    * not sent -- back to `:pending`, to be dispatched again. Nothing reached the
      device, so this is the first time the script runs there.
    * sent -- `:abandoned`, and finished. The script may have run, and running an
      operator's script a second time without being asked is what
      `max_attempts: 1` on the device worker exists to prevent. A job that
      crashed after sending would otherwise send it again on every pass, without
      end.

  Lifeline only discards a job once it has been `executing` for its
  `rescue_after`, so a device orphaned this way waits that long before it is
  settled here. Until then its job still counts as live, below.

  Only rows older than `older_than` are touched, so devices genuinely mid-script
  are left alone. The default is a wide margin over the ~31s a device job can
  live for: `NervesHub.Scripts.Runner` stops itself a second after the caller's
  timeout.

  Age alone is not enough, though. A device job waits in the `script_runners`
  queue before it runs, and on a saturated queue — or one paused through a deploy
  — that wait can outlast the cutoff while the job is perfectly healthy.
  Releasing such a row would put a second job in the queue for a device that
  already has one. So a row is settled only when no job is left to run it.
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

  # The devices this run still has a job for, in any state that can yet run it.
  # `oban_jobs` is queried as a plain table rather than through `Oban.Job`, so
  # nothing here depends on Oban's schema module.
  #
  # A `discarded` or `cancelled` job is deliberately not live: it will never run,
  # which is exactly when its row needs releasing.
  defp live_job_device_ids(runner_id) do
    from(j in "oban_jobs",
      where: j.worker == ^@device_worker,
      where: j.state in ^@live_job_states,
      where: fragment("(? ->> 'script_runner_id')::bigint = ?", j.args, ^runner_id),
      select: type(fragment("(? ->> 'device_id')::bigint", j.args), :integer)
    )
  end
end

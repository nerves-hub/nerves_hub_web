defmodule NervesHub.Workers.PerProductTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Fixtures
  alias NervesHub.Workers.CheckAnomalies
  alias NervesHub.Workers.CheckPeers
  alias NervesHub.Workers.PerProduct

  setup do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    ids = for n <- 1..5, do: Fixtures.product_fixture(user, org, %{name: "product-#{n}"}).id

    %{ids: ids}
  end

  test "queues a job per product, and none for one with a job waiting or running", %{ids: ids} do
    [waiting, running, done, _fourth, _fifth] = ids

    {:ok, _job} = Oban.insert(CheckPeers.new(%{product_id: waiting}))
    {:ok, %{id: running_id}} = Oban.insert(CheckPeers.new(%{product_id: running}))
    {:ok, %{id: done_id}} = Oban.insert(CheckPeers.new(%{product_id: done}))
    Repo.update_all(where(Oban.Job, id: ^running_id), set: [state: "executing"])
    Repo.update_all(where(Oban.Job, id: ^done_id), set: [state: "completed"])

    # Queued by an earlier run. (Every insert in the test's transaction shares
    # its `now()` as `scheduled_at`, and a unique index would hide a second.)
    an_hour_ago = DateTime.add(DateTime.utc_now(), -1, :hour)
    Repo.update_all(Oban.Job, set: [inserted_at: an_hour_ago, scheduled_at: an_hour_ago])
    # Another worker's job for the product doesn't count.
    {:ok, _job} = Oban.insert(CheckAnomalies.new(%{product_id: done}))

    # A product given twice gets one job.
    assert :ok = PerProduct.queue(CheckPeers, ids ++ [done])

    for id <- ids do
      assert [%Oban.Job{queue: "anomalies"}] = incomplete(CheckPeers, id)
    end

    # The three it had, and one for each product but the two still queued.
    assert jobs(CheckPeers) == 6

    assert :ok = PerProduct.queue(CheckPeers, ids)
    assert :ok = PerProduct.queue(CheckPeers, [])
    assert jobs(CheckPeers) == 6
  end

  test "sends the same queries for five products as for one", %{ids: [one | _rest] = ids} do
    queries_for_one = queries_sent(fn -> :ok = PerProduct.queue(CheckPeers, [one]) end)
    queries_for_five = queries_sent(fn -> :ok = PerProduct.queue(CheckAnomalies, ids) end)

    assert jobs(CheckPeers) == 1
    assert jobs(CheckAnomalies) == 5

    assert length(queries_for_one) == length(queries_for_five)
    assert Enum.count(queries_for_five, &(&1 =~ ~r/^INSERT/)) == 1
  end

  defp jobs(worker), do: Repo.aggregate(where(Oban.Job, worker: ^Oban.Worker.to_string(worker)), :count)

  defp incomplete(worker, product_id) do
    Oban.Job
    |> where(worker: ^Oban.Worker.to_string(worker))
    |> where([j], j.state in ~w(available scheduled executing retryable))
    |> where([j], fragment("? @> ?", j.args, ^%{product_id: product_id}))
    |> Repo.all()
  end

  # The SQL of each query `fun` sends, in order. The handler runs in whichever
  # process sends a query, so other tests' are left out.
  defp queries_sent(fun) do
    test_pid = self()
    handler_id = "per-product-queries-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:nerves_hub, :repo, :query],
      fn _event, _measurements, %{query: query}, _config ->
        if self() == test_pid, do: send(test_pid, {handler_id, query})
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler_id)
    end

    sent_queries(handler_id)
  end

  defp sent_queries(handler_id) do
    receive do
      {^handler_id, query} -> [query | sent_queries(handler_id)]
    after
      0 -> []
    end
  end
end

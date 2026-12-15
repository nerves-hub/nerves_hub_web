defmodule NervesHub.Workers.ScriptRunnerDispatchTest do
  @moduledoc """
  Pacing a run: mostly, how many device jobs each pass inserts.
  """

  use NervesHub.DataCase, async: false

  alias NervesHub.Fixtures
  alias NervesHub.ScriptRunners
  alias NervesHub.ScriptRunners.ScriptRunner
  alias NervesHub.Workers.ScriptRunnerDevice
  alias NervesHub.Workers.ScriptRunnerDispatch

  setup do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user)
    firmware = Fixtures.firmware_fixture(org_key, product)

    %{user: user, org: org, product: product, firmware: firmware}
  end

  # From the worker, so these follow config changes.
  defp ceiling(), do: ScriptRunnerDispatch.ceiling()

  # `device_count` connected devices, plus `:offline` never-connected ones.
  defp run_with(ctx, device_count, opts \\ []) do
    tag = "run-#{System.unique_integer([:positive])}"

    for _ <- 1..device_count//1 do
      ctx.org
      |> Fixtures.device_fixture(ctx.product, ctx.firmware, %{tags: [tag]})
      |> Fixtures.device_connection_fixture()
    end

    for _ <- 1..Keyword.get(opts, :offline, 0)//1 do
      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: [tag]})
    end

    # Names are unique per product.
    {:ok, runner, []} =
      ScriptRunners.create(ctx.product, ctx.user, %{
        description: "A test run",
        name: "Say hi #{tag}",
        text: Keyword.get(opts, :text, "IO.puts(:hi)"),
        filter_type: :tags,
        filter: %{tags: [tag], tag_operator: :or}
      })

    runner
  end

  # Another product in the same org, for sharing between products.
  defp other_product(ctx) do
    product = Fixtures.product_fixture(ctx.user, ctx.org)
    org_key = Fixtures.org_key_fixture(ctx.org, ctx.user)

    %{ctx | product: product, firmware: Fixtures.firmware_fixture(org_key, product)}
  end

  defp dispatch(runner) do
    perform_job(ScriptRunnerDispatch, %{"script_runner_id" => runner.id})
  end

  defp device_jobs_for(runner) do
    all_enqueued(worker: ScriptRunnerDevice)
    |> Enum.filter(&(&1.args["script_runner_id"] == runner.id))
  end

  defp reload(runner), do: Repo.get!(ScriptRunner, runner.id)

  # A run's device rows in identifier order. Full module name: `ScriptRunnerDevice`
  # here is the worker.
  defp device_results(runner) do
    NervesHub.ScriptRunners.ScriptRunnerDevice
    |> where([srd], srd.script_runner_id == ^runner.id)
    |> Repo.all()
    |> Repo.preload(:device)
    |> Enum.sort_by(& &1.device.identifier)
  end

  describe "pacing a single run" do
    test "a lone run gets the whole ceiling", ctx do
      runner = run_with(ctx, 3)

      assert {:snooze, _} = dispatch(runner)

      # Fewer devices than the ceiling, so all go at once.
      assert length(device_jobs_for(runner)) == 3
      assert ScriptRunners.status_counts(runner) == %{running: 3}
    end

    test "never queues more than the ceiling at a time", ctx do
      runner = run_with(ctx, ceiling() + 25)

      assert {:snooze, _} = dispatch(runner)

      assert length(device_jobs_for(runner)) == ceiling(),
             "a run larger than the ceiling must not queue every device at once"

      assert ScriptRunners.unfinished_device_counts(runner.id).pending == 25
    end

    test "tops up as devices finish, and finishes the run", ctx do
      runner = run_with(ctx, 4)

      assert {:snooze, _} = dispatch(runner)
      assert length(device_jobs_for(runner)) == 4

      for result <- device_results(runner) do
        ScriptRunners.record_device_result(runner.id, result.device_id, :completed, "done")
      end

      assert :ok = dispatch(runner)

      assert reload(runner).status == :completed
      assert reload(runner).finished_at
    end

    test "marks the run running on its first pass", ctx do
      runner = run_with(ctx, 1)
      assert reload(runner).status == :pending

      assert {:snooze, _} = dispatch(runner)

      assert reload(runner).status == :running
      assert reload(runner).started_at
    end

    test "does not re-dispatch devices already out", ctx do
      runner = run_with(ctx, 3)

      assert {:snooze, _} = dispatch(runner)
      assert length(device_jobs_for(runner)) == 3

      # Nothing has answered, so there's no room and nothing to claim.
      assert {:snooze, _} = dispatch(runner)

      assert length(device_jobs_for(runner)) == 3,
             "a device already dispatched must not be sent the script twice"
    end
  end

  describe "sharing between concurrent runs" do
    test "two runs each get half the ceiling", ctx do
      first = run_with(ctx, ceiling())
      second = run_with(ctx, ceiling())

      assert {:snooze, _} = dispatch(first)
      assert {:snooze, _} = dispatch(second)

      assert length(device_jobs_for(first)) == div(ceiling(), 2)
      assert length(device_jobs_for(second)) == div(ceiling(), 2)
    end

    test "four runs each get a quarter", ctx do
      runners = for _ <- 1..4, do: run_with(ctx, ceiling())

      for runner <- runners, do: assert({:snooze, _} = dispatch(runner))

      for runner <- runners do
        assert length(device_jobs_for(runner)) == div(ceiling(), 4)
      end

      total = Enum.sum(Enum.map(runners, &length(device_jobs_for(&1))))

      assert total == ceiling(), "the shares must add up to the ceiling, not exceed it"
    end

    test "a small run is not starved behind a huge one", ctx do
      huge = run_with(ctx, ceiling() * 2)
      small = run_with(ctx, 5)

      assert {:snooze, _} = dispatch(huge)
      assert {:snooze, _} = dispatch(small)

      # Without pacing, the huge run would hold every slot.
      assert length(device_jobs_for(small)) == 5
      assert length(device_jobs_for(huge)) == div(ceiling(), 2)
    end

    test "a share grows back as other runs finish", ctx do
      first = run_with(ctx, ceiling() * 2)
      second = run_with(ctx, ceiling())

      assert {:snooze, _} = dispatch(first)
      assert length(device_jobs_for(first)) == div(ceiling(), 2)

      {:ok, _second} = ScriptRunners.mark_finished(second)

      for result <- device_results(first), result.status == :running do
        ScriptRunners.record_device_result(first.id, result.device_id, :completed, "done")
      end

      assert {:snooze, _} = dispatch(first)

      assert length(device_jobs_for(first)) == div(ceiling(), 2) + ceiling(),
             "with the other run gone, the whole ceiling is available again"
    end

    test "a product's many runs don't crowd out another product's run", ctx do
      busy = for _ <- 1..3, do: run_with(ctx, ceiling())
      quiet = run_with(other_product(ctx), ceiling())

      for runner <- [quiet | busy], do: assert({:snooze, _} = dispatch(runner))

      # Half the ceiling per product, then split between that product's runs.
      assert length(device_jobs_for(quiet)) == div(ceiling(), 2)

      for runner <- busy do
        assert length(device_jobs_for(runner)) == ceiling() |> div(2) |> div(3)
      end
    end

    test "devices already out count against a shrinking share", ctx do
      runner = run_with(ctx, ceiling())

      assert {:snooze, _} = dispatch(runner)
      assert length(device_jobs_for(runner)) == ceiling()

      # Three more runs shrink the share to a quarter. Devices already out aren't
      # recalled, so this pass adds nothing.
      for _ <- 1..3, do: run_with(ctx, 10)

      assert {:snooze, _} = dispatch(runner)

      assert length(device_jobs_for(runner)) == ceiling(),
             "a shrunk share must stop new dispatches, not cancel ones in flight"
    end
  end

  describe "recovery" do
    test "a device stuck running is released and dispatched again", ctx do
      runner = run_with(ctx, 2)

      claimed = ScriptRunners.claim_pending_devices(runner.id, 2)

      # Backdated, as if a node died holding these rows.
      Repo.update_all(
        from(srd in NervesHub.ScriptRunners.ScriptRunnerDevice, where: srd.script_runner_id == ^runner.id),
        set: [started_at: DateTime.add(DateTime.utc_now(), -10, :minute)]
      )

      assert {:snooze, _} = dispatch(runner)

      assert Enum.sort(Enum.map(device_jobs_for(runner), & &1.args["device_id"])) == Enum.sort(claimed)
    end

    # A device whose job is still queued isn't stuck, however long it waits;
    # releasing it would run the script twice.
    #
    # Asserted on `started_at`, not job count: under the sandbox's frozen `now()` a
    # duplicate job would collide on the `oban_jobs (args, scheduled_at, worker)`
    # index and be dropped anyway.
    test "a device whose job is still queued is left alone, however old", ctx do
      runner = run_with(ctx, 1)

      assert {:snooze, _} = dispatch(runner)
      assert [_job] = device_jobs_for(runner)

      long_ago = DateTime.add(DateTime.utc_now(), -10, :minute)

      Repo.update_all(
        from(srd in NervesHub.ScriptRunners.ScriptRunnerDevice, where: srd.script_runner_id == ^runner.id),
        set: [started_at: long_ago]
      )

      assert {:snooze, _} = dispatch(runner)

      [result] = device_results(runner)
      assert result.status == :running
      assert result.started_at == long_ago, "the device was released and claimed a second time"
    end
  end

  describe "offline devices" do
    test "are recorded offline by the pass, with no job each", ctx do
      runner = run_with(ctx, 0, offline: 3)
      :ok = ScriptRunners.subscribe(runner)

      assert {:snooze, _} = dispatch(runner)

      assert device_jobs_for(runner) == [], "an offline device was queued a job that would send it nothing"
      assert ScriptRunners.status_counts(runner) == %{offline: 3}

      for result <- device_results(runner) do
        assert result.finished_at
        assert is_nil(result.sent_at), "nothing was sent to an offline device"
      end

      assert_receive {:script_runner, :device_finished, %{status: :offline}}
    end

    test "only the connected devices of a pass are queued", ctx do
      runner = run_with(ctx, 2, offline: 2)

      assert {:snooze, _} = dispatch(runner)

      assert length(device_jobs_for(runner)) == 2
      assert ScriptRunners.status_counts(runner) == %{running: 2, offline: 2}

      queued = MapSet.new(device_jobs_for(runner), & &1.args["device_id"])

      for result <- device_results(runner) do
        assert MapSet.member?(queued, result.device_id) == (result.status == :running)
      end
    end

    test "do not hold their place in the share", ctx do
      runner = run_with(ctx, 0, offline: ceiling() + 25)

      assert {:snooze, _} = dispatch(runner)
      assert ScriptRunners.unfinished_device_counts(runner.id).pending == 25

      # Settled, not in flight, so the next pass gets the whole share.
      assert {:snooze, _} = dispatch(runner)
      assert ScriptRunners.unfinished_device_counts(runner.id).pending == 0
      assert ScriptRunners.status_counts(runner) == %{offline: ceiling() + 25}
    end

    test "a connected device moved to another org since creation is not queued", ctx do
      runner = run_with(ctx, 2)
      [moved, stayed] = Enum.map(device_results(runner), & &1.device)

      other_org = Fixtures.org_fixture(ctx.user, %{name: "other-org"})
      other_product = Fixtures.product_fixture(ctx.user, other_org)
      {:ok, _moved} = NervesHub.Devices.move(moved, other_product, ctx.user)

      assert {:snooze, _} = dispatch(runner)

      assert [%{args: %{"device_id" => queued}}] = device_jobs_for(runner)
      assert queued == stayed.id
      assert ScriptRunners.status_counts(runner) == %{running: 1, offline: 1}
    end

    test "a run of only offline devices finishes on the following pass", ctx do
      runner = run_with(ctx, 0, offline: 2)

      assert {:snooze, _} = dispatch(runner)
      assert :ok = dispatch(runner)

      assert reload(runner).status == :completed
    end
  end

  describe "a run that has gone away" do
    test "cancels itself when the run no longer exists", _ctx do
      assert {:cancel, message} = dispatch(%ScriptRunner{id: 0, text: ""})
      assert message =~ "no longer exists"
    end

    test "does nothing for a run already completed", ctx do
      runner = run_with(ctx, 1)
      {:ok, runner} = ScriptRunners.mark_finished(runner)

      assert :ok = dispatch(runner)
      assert device_jobs_for(runner) == []
    end
  end

  # Pass config directly; `Application.put_env/3` is global.
  describe "ceiling/1" do
    test "is the configured queue limit" do
      configured =
        :nerves_hub
        |> Application.fetch_env!(Oban)
        |> Keyword.fetch!(:queues)
        |> Keyword.fetch!(:script_runners)

      assert ScriptRunnerDispatch.ceiling() == configured
    end

    test "follows the config rather than a copy of the number" do
      assert ScriptRunnerDispatch.ceiling(queues: [script_runners: 42]) == 42,
             "retuning the queue limit must retune the share, or the two drift apart"
    end

    test "reads the limit out of a queue configured with options" do
      assert ScriptRunnerDispatch.ceiling(queues: [script_runners: [limit: 17]]) == 17
    end

    test "falls back to a sane number when the queue is not configured" do
      assert ScriptRunnerDispatch.ceiling(queues: [other: 1]) == 500,
             "a missing queue must not make the share arithmetic divide by nil"
    end
  end

  # `oban_jobs` args are capped at 2704 bytes by a btree index, so the script
  # must not be in them.
  test "leaves the script out of the device jobs, so a long one can be dispatched", ctx do
    runner = run_with(ctx, 1, text: "# " <> Base.encode64(:crypto.strong_rand_bytes(6_000)))

    assert {:snooze, _} = dispatch(runner)

    [job] = device_jobs_for(runner)
    assert Map.keys(job.args) |> Enum.sort() == ["device_id", "script_runner_id"]
  end
end

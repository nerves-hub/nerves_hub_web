defmodule NervesHub.Workers.RequeueStrandedScriptRunnersTest do
  @moduledoc """
  The cron job that gives a run a new dispatcher when its own was discarded.
  """
  use NervesHub.DataCase, async: false

  alias NervesHub.Fixtures
  alias NervesHub.ScriptRunners
  alias NervesHub.ScriptRunners.ScriptRunner
  alias NervesHub.ScriptRunners.ScriptRunnerDevice
  alias NervesHub.Workers.RequeueStrandedScriptRunners
  alias NervesHub.Workers.ScriptRunnerDispatch

  setup do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user)
    firmware = Fixtures.firmware_fixture(org_key, product)

    %{user: user, org: org, product: product, firmware: firmware}
  end

  defp create_run(ctx) do
    tag = "requeue-#{System.unique_integer([:positive])}"
    Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: [tag]})

    {:ok, runner, []} =
      ScriptRunners.create(ctx.product, ctx.user, %{
        description: "A test run",
        name: "Say hi #{tag}",
        text: "IO.puts(:hi)",
        filter_type: :tags,
        filter: %{tags: [tag], tag_operator: :or}
      })

    runner
  end

  # A run's device rows in identifier order.
  defp device_results(runner) do
    ScriptRunnerDevice
    |> where([srd], srd.script_runner_id == ^runner.id)
    |> Repo.all()
    |> Repo.preload(:device)
    |> Enum.sort_by(& &1.device.identifier)
  end

  defp dispatch_jobs_for(runner) do
    all_enqueued(worker: ScriptRunnerDispatch)
    |> Enum.filter(&(&1.args["script_runner_id"] == runner.id))
  end

  # Stands in for a dispatcher that exhausted its attempts. `scheduled_at` is
  # backdated too: the sandbox freezes `now()`, so the replacement would otherwise
  # collide with this row on the `oban_jobs (args, scheduled_at, worker)` index.
  defp discard_pacer(runner) do
    Repo.update_all(
      from(j in "oban_jobs",
        where: j.worker == "NervesHub.Workers.ScriptRunnerDispatch",
        where: fragment("(? ->> 'script_runner_id')::bigint = ?", j.args, ^runner.id)
      ),
      set: [state: "discarded", scheduled_at: NaiveDateTime.add(NaiveDateTime.utc_now(), -10, :minute)]
    )

    assert dispatch_jobs_for(runner) == []
  end

  test "runs cleanly when nothing is stranded" do
    assert :ok = perform_job(RequeueStrandedScriptRunners, %{})
  end

  test "gives a new pacer to a run that lost its own", ctx do
    runner = create_run(ctx)
    discard_pacer(runner)

    assert :ok = perform_job(RequeueStrandedScriptRunners, %{})

    assert [_job] = dispatch_jobs_for(runner)
  end

  # The replacement dispatcher works: it dispatches the devices and finishes the run.
  test "the new pacer works the run through to the end", ctx do
    runner = create_run(ctx)
    discard_pacer(runner)

    assert :ok = perform_job(RequeueStrandedScriptRunners, %{})
    [job] = dispatch_jobs_for(runner)

    assert {:snooze, _} = perform_job(ScriptRunnerDispatch, job.args)

    for result <- device_results(runner) do
      _ = ScriptRunners.record_device_result(runner.id, result.device_id, :completed, "done")
    end

    assert :ok = perform_job(ScriptRunnerDispatch, job.args)
    assert Repo.get!(ScriptRunner, runner.id).status == :completed
  end

  test "leaves a run that still has a pacer alone", ctx do
    runner = create_run(ctx)

    assert :ok = perform_job(RequeueStrandedScriptRunners, %{})

    assert [_only_one] = dispatch_jobs_for(runner)
  end

  test "a completed run is not given a pacer it has no use for", ctx do
    runner = create_run(ctx)
    discard_pacer(runner)
    {:ok, _} = ScriptRunners.mark_finished(runner)

    assert :ok = perform_job(RequeueStrandedScriptRunners, %{})

    assert dispatch_jobs_for(runner) == []
  end
end

defmodule NervesHub.Scripts.RunnerTest do
  use ExUnit.Case, async: true

  alias NervesHub.Consoles.PubSub
  alias NervesHub.Scripts.Runner

  @device_id 999_999

  # `Runner.send/3` only reads `device.id` and `command.text`, so there is no
  # need to put either in the database to exercise the runner itself.
  defp device(), do: %{id: System.unique_integer([:positive])}

  defp start_runner(device, timeout) do
    :ok = Phoenix.PubSub.subscribe(NervesHub.PubSub, "device:#{device.id}")

    # `Task.async` stands in for the callers that leaked runners: it exits
    # `:normal` once the call returns, which a linked runner ignores.
    task = Task.async(fn -> Runner.send(device, %{text: "IO.puts(:hi)"}, timeout) end)

    assert_receive {:run_script, runner, "IO.puts(:hi)", ^timeout}, 1_000

    {task, runner}
  end

  # The runner joins the user console group while it handles
  # `{:error, :incompatible_version}`. `Group.join/3` only returns once the
  # member is in the local table that `Group.dispatch/3` reads, so after that
  # message is handled, console output broadcast from here reaches the runner.
  # `:sys.get_state/1` is answered after every message sent before it.
  defp wait_for_console_subscription(runner) do
    _ = :sys.get_state(runner)
    :ok
  end

  test "stops itself when nothing answers the script" do
    device = device()
    {task, runner} = start_runner(device, 50)
    ref = Process.monitor(runner)

    assert {:error, message} = Task.await(task, 5_000)
    assert message =~ "did not respond"

    # Before the deadline was added the runner outlived its caller for the life
    # of the node, holding a console subscription and buffering device output.
    assert_receive {:DOWN, ^ref, :process, ^runner, :normal}, 5_000
  end

  test "returns the device's output and stops" do
    device = device()
    {task, runner} = start_runner(device, to_timeout(second: 5))
    ref = Process.monitor(runner)

    send(runner, {:output, "hello from the device"})

    assert {:ok, "hello from the device"} = Task.await(task, 5_000)
    assert_receive {:DOWN, ^ref, :process, ^runner, :normal}, 1_000
  end

  describe "send/3" do
    test "falls back to console broadcast and subscribes when device replies {:error, :incompatible_version}" do
      device_id = @device_id + 2
      device = %{id: device_id}
      command = %{text: "echo fallback"}

      Phoenix.PubSub.subscribe(NervesHub.PubSub, "device:#{device_id}")

      task =
        Task.async(fn ->
          Runner.send(device, command, 2_000)
        end)

      assert_receive {:run_script, runner_pid, "echo fallback", _timeout}, 1_000

      send(runner_pid, {:error, :incompatible_version})
      wait_for_console_subscription(runner_pid)

      PubSub.broadcast_to_user_console(device_id, "up", %{"data" => "line1\n"})
      PubSub.broadcast_to_user_console(device_id, "up", %{"data" => "line2\n"})
      PubSub.broadcast_to_user_console(device_id, "up", %{"data" => "[NERVESHUB:END]\n"})

      assert {:ok, result} = Task.await(task, 3_000)
      assert String.contains?(result, "line1")
      assert String.contains?(result, "line2")
    end

    test "a caller that declined the console fallback is told the device cannot run scripts" do
      device = device()

      Phoenix.PubSub.subscribe(NervesHub.PubSub, "device:#{device.id}")

      task =
        Task.async(fn ->
          Runner.send(device, %{text: "echo nope"}, timeout: 2_000, console_fallback?: false)
        end)

      assert_receive {:run_script, runner_pid, "echo nope", _timeout}, 1_000

      send(runner_pid, {:error, :incompatible_version})

      # Answered rather than waited out: the bulk caller records `:unsupported`
      # for this device instead of holding a slot open for the full deadline.
      assert {:error, :unsupported} = Task.await(task, 1_000)
    end

    test "buffers partial console output until [NERVESHUB:END] marker" do
      device_id = @device_id + 3
      device = %{id: device_id}
      command = %{text: "echo partial"}

      Phoenix.PubSub.subscribe(NervesHub.PubSub, "device:#{device_id}")

      task =
        Task.async(fn ->
          Runner.send(device, command, 2_000)
        end)

      assert_receive {:run_script, runner_pid, "echo partial", _timeout}, 1_000

      send(runner_pid, {:error, :incompatible_version})
      wait_for_console_subscription(runner_pid)

      PubSub.broadcast_to_user_console(device_id, "up", %{"data" => "partial out"})
      PubSub.broadcast_to_user_console(device_id, "up", %{"data" => "put\n[NERVESHUB:END]\n"})

      assert {:ok, result} = Task.await(task, 3_000)
      assert String.contains?(result, "partial output")
    end
  end

  describe "handle_info" do
    test "unhandled messages are ignored and GenServer stays alive" do
      {:ok, pid} = Runner.start_link(%{id: @device_id + 4})

      send(pid, :some_unhandled_message)
      Process.sleep(10)

      assert Process.alive?(pid)
    end
  end
end

defmodule NervesHub.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring
  access to the application's data layer.

  You may define functions here to be used as helpers in
  your tests.

  Finally, if the test case interacts with the database,
  it cannot be async. For this reason, every test runs
  inside a transaction which is reset at the beginning
  of the test unless the test case is marked as async.
  """

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox, as: SQLSandbox
  alias NervesHub.Products.HealthProfiles.Cache

  using do
    quote do
      use DefaultMocks
      use Oban.Testing, repo: NervesHub.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import NervesHub.DataCase

      alias NervesHub.Repo

      @moduletag :tmp_dir
    end
  end

  setup tags do
    :ok = SQLSandbox.checkout(NervesHub.Repo)

    # The profile cache outlives the sandbox transaction that is about to be
    # rolled back underneath it.
    :ok = Cache.reset()

    if !tags[:async] do
      SQLSandbox.mode(NervesHub.Repo, {:shared, self()})
    end

    :ok
  end

  @doc """
  Stops the rate limiters' clock moving, for the rest of the test.

  The `Hammer` token buckets behind `NervesHub.RateLimit.*` refill from
  `System.system_time(:millisecond)`, a fraction of a token at a time. A test
  that spends a bucket and then expects the next hit to be denied fails
  whenever enough time passes between the two hits for a token to arrive, as
  it can on a loaded runner. With the clock held, a denial comes from the
  limit and never from how long the test took.

  Use it as `setup :freeze_rate_limit_clock`. Only
  `System.system_time(:millisecond)` is held, and only in the test process:
  other units, `DateTime.utc_now/0` and every other process keep the real
  clock. `NervesHub.RateLimit.FrozenClockTest` fails if Hammer stops reading
  the time from there.
  """
  def freeze_rate_limit_clock(_context) do
    now = System.system_time(:millisecond)

    Mimic.stub(System, :system_time, fn
      :millisecond -> now
      unit -> Mimic.call_original(System, :system_time, [unit])
    end)

    :ok
  end

  @doc """
  Waits for midnight UTC to pass if it's seconds away.

  For a test of code that reads today's date itself. Without it, midnight can
  pass between the test reading the date and the code doing the same. Code that
  takes a time zone needs no wait: give it
  `NervesHub.Support.Utils.midday_time_zone/0`.
  """
  def wait_out_midnight() do
    now = DateTime.utc_now()
    midnight = now |> DateTime.to_date() |> Date.add(1) |> DateTime.new!(~T[00:00:00])
    milliseconds_left = DateTime.diff(midnight, now, :millisecond)

    if milliseconds_left < 10_000, do: Process.sleep(milliseconds_left + 1)

    :ok
  end

  @doc """
  A helper that transform changeset errors to a map of messages.

      assert {:error, changeset} = Accounts.create_user(%{password: "short"})
      assert "password is too short" in errors_on(changeset).password
      assert %{password: ["password is too short"]} = errors_on(changeset)

  """
  def errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Enum.reduce(opts, message, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
  end
end

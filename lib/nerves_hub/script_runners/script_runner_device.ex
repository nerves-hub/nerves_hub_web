defmodule NervesHub.ScriptRunners.ScriptRunnerDevice do
  @moduledoc """
  One targeted device's outcome in a run.

  Every targeted device gets a row up front, including those nothing is ever
  sent to.
  """

  use Ecto.Schema

  alias NervesHub.Devices.Device
  alias NervesHub.ScriptRunners.ScriptRunner

  @type t :: %__MODULE__{}

  @typedoc """
    * `:pending` - not yet claimed by the dispatcher
    * `:running` - claimed; the job is queued or waiting on the device
    * `:completed` - the device answered; `output` holds the answer, including
      any error the script raised
    * `:failed` - reserved for a runner error other than a timeout;
      `Runner.send/3` returns none, so nothing sets it
    * `:timed_out` - no answer within 30 seconds
    * `:offline` - not connected when its turn came, or deleted or moved out of
      the run's product since; nothing was sent
    * `:unsupported` - the client is too old to run scripts
    * `:abandoned` - sent, but the job died before recording an outcome. Never
      resent.

  See `NervesHub.ScriptRunners.release_stale_devices/2` for how stuck
  `:running` rows are settled.
  """
  @type status :: :pending | :running | terminal_status()

  @typedoc """
  Every status except `:pending` and `:running`.
  """
  @type terminal_status :: :completed | :failed | :timed_out | :offline | :unsupported | :abandoned

  @typedoc """
  Every terminal status except `:completed`.
  """
  @type problem_status :: :failed | :timed_out | :offline | :unsupported | :abandoned

  @statuses [
    :pending,
    :running,
    :completed,
    :failed,
    :timed_out,
    :offline,
    :unsupported,
    :abandoned
  ]

  @terminal_statuses [:completed, :failed, :timed_out, :offline, :unsupported, :abandoned]

  @problem_statuses @terminal_statuses -- [:completed]

  schema "script_runner_devices" do
    belongs_to(:script_runner, ScriptRunner)
    belongs_to(:device, Device)

    field(:status, Ecto.Enum, values: @statuses, default: :pending)
    # Redacted: device output can hold credentials.
    field(:output, :string, redact: true)

    # First line of `output`, capped. Set by `ScriptRunners.filter_devices/2`.
    field(:output_preview, :string, virtual: true, redact: true)

    field(:started_at, :utc_datetime_usec)

    # See `NervesHub.ScriptRunners.mark_sent/2`.
    field(:sent_at, :utc_datetime_usec)

    field(:finished_at, :utc_datetime_usec)

    # When retention cleared `output`. See `NervesHub.ScriptRunners.expire_output/2`.
    field(:output_expired_at, :utc_datetime_usec)

    timestamps()
  end

  @doc """
  Every field except `output`, for listing pages of rows cheaply.
  """
  @spec fields_without_output() :: [atom(), ...]
  def fields_without_output(), do: __schema__(:fields) -- [:output]

  @doc """
  Every status a device row can end on.
  """
  @spec terminal_statuses() :: [terminal_status(), ...]
  def terminal_statuses(), do: @terminal_statuses

  @doc """
  The terminal statuses the run pages count as problems: all but `:completed`.
  """
  @spec problem_statuses() :: [problem_status(), ...]
  def problem_statuses(), do: @problem_statuses

  @doc """
  Every status a device row can hold.
  """
  @spec statuses() :: [status(), ...]
  def statuses(), do: @statuses

  @doc """
  A status as a person reads it: `:timed_out` is "Timed out".
  """
  @spec status_label(status()) :: String.t()
  def status_label(:pending), do: "Pending"
  def status_label(:running), do: "Running"
  def status_label(:completed), do: "Completed"
  def status_label(:failed), do: "Failed"
  def status_label(:timed_out), do: "Timed out"
  def status_label(:offline), do: "Offline"
  def status_label(:unsupported), do: "Unsupported"
  def status_label(:abandoned), do: "Abandoned"
end

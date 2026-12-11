defmodule NervesHubWeb.Components.AnomalyDismissal do
  @moduledoc """
  The two answers a member gives when dismissing an anomaly, shared by every
  place that asks: the device's Health tab, the devices list's peek and the
  product's Anomalies page.
  """

  alias NervesHub.Anomalies.Anomaly

  @typedoc "A dismissal being filled in: the answer's value and the note so far."
  @type dismissing() :: %{:feedback => String.t(), :note => String.t(), optional(atom()) => term()}

  @doc """
  Each answer as `{value, title, detail}`, in the order a dialog lists them,
  the detail saying what it does to the metric's usual range.
  """
  @spec options() :: [{String.t(), String.t(), String.t()}, ...]
  def options() do
    [
      {"expected", "Expected change", "It changed on purpose. Its usual range is relearned from the new level."},
      {"not_a_problem", "Not a problem",
       "Nothing was wrong. It counts as a false alarm, and its usual range is relearned too."}
    ]
  end

  @doc "The feedback an answer's value stands for, or `:error` for anything else."
  @spec feedback(term()) :: {:ok, :expected | :not_a_problem} | :error
  def feedback("expected"), do: {:ok, :expected}
  def feedback("not_a_problem"), do: {:ok, :not_a_problem}
  def feedback(_other), do: :error

  @doc """
  A dismissal being filled in, with the answer and note from a form's change
  event. An answer that isn't one of `options/0` keeps the one it had, and
  the note is cut to `Anomaly.note_max_length/0`.
  """
  @spec change(dismissing(), map()) :: dismissing()
  def change(dismissing, params) do
    feedback = if match?({:ok, _}, feedback(params["feedback"])), do: params["feedback"], else: dismissing.feedback
    note = if is_binary(params["note"]), do: String.slice(params["note"], 0, Anomaly.note_max_length())

    %{dismissing | feedback: feedback, note: note || dismissing.note}
  end
end

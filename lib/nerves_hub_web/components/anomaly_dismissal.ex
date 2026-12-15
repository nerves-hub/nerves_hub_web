defmodule NervesHubWeb.Components.AnomalyDismissal do
  @moduledoc """
  The two answers a member gives when dismissing an anomaly with a note.

  The dialogs on the device's Health tab and on the Anomalies tab of the
  product's Health signals page ask them; the devices list's peek sends
  either answer without a note. `NervesHub.Anomalies.parse_feedback/1` turns
  an answer's value into the feedback `dismiss/4` takes.
  """

  alias NervesHub.Anomalies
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

  @doc """
  A dismissal being filled in, with the answer and note from a form's change event.

  An answer that isn't one of `options/0` keeps the one it had, and the note
  is cut to `Anomaly.note_max_length/0`.
  """
  @spec change(dismissing(), map()) :: dismissing()
  def change(dismissing, params) do
    feedback =
      if match?({:ok, _}, Anomalies.parse_feedback(params["feedback"])),
        do: params["feedback"],
        else: dismissing.feedback

    note = if is_binary(params["note"]), do: String.slice(params["note"], 0, Anomaly.note_max_length())

    %{dismissing | feedback: feedback, note: note || dismissing.note}
  end
end

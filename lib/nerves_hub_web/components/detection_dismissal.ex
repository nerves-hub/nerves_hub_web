defmodule NervesHubWeb.Components.DetectionDismissal do
  @moduledoc """
  The dialog that dismisses a threshold or a flapping connection: what it
  was, one of two answers, and a note.

  The Health signals page asks it for a flapping connection, and the
  device's Health tab for either. The answers are those
  `NervesHub.Anomalies.parse_feedback/1` takes, in the words of what's
  dismissed, and `AnomalyDismissal.change/2` keeps them as they're changed.
  Its events are named for its `id`: `<id>-change` as it changes, `<id>`
  when it's sent and `<id>-cancel`.
  """

  use NervesHubWeb, :component

  alias NervesHub.HealthDetections.Detection
  alias NervesHubWeb.Components.Dialog
  alias Phoenix.LiveView.JS

  attr(:id, :string, required: true)
  attr(:dismissing, :map, required: true, doc: "`%{detection: detection, feedback: value, note: text}`")
  attr(:options, :list, required: true, doc: "`{value, title, detail}` for each answer")

  slot(:subtitle, required: true, doc: "what's being dismissed")
  slot(:note, required: true, doc: "when it can be raised again")

  def dialog(assigns) do
    ~H"""
    <Dialog.confirm id={@id} title="What was it?" on_cancel={JS.push("#{@id}-cancel")}>
      <:subtitle>{render_slot(@subtitle)}</:subtitle>
      <form id={"#{@id}-form"} phx-change={"#{@id}-change"} phx-submit={@id} class="flex flex-col gap-3">
        <input type="hidden" name="detection_id" value={@dismissing.detection.id} />
        <div role="radiogroup" aria-label="What was it?" class="flex flex-col gap-1">
          <label :for={{value, title, detail} <- @options} class="flex cursor-pointer items-start gap-2.5 py-1.5">
            <span class="flex h-4.5 shrink-0 items-center">
              <input
                type="radio"
                name="feedback"
                value={value}
                checked={@dismissing.feedback == value}
                class="size-4 border-line-strong bg-surface-raised text-primary checked:border-current checked:bg-current checked:bg-none checked:inset-ring-3 checked:inset-ring-surface-raised focus:ring-0 focus:ring-offset-0 focus-visible:ring-2 focus-visible:ring-focus-ring light:text-indigo-600"
              />
            </span>
            <span class="flex flex-col gap-0.5">
              <span class="text-ui/4.5 font-medium text-content-strong">{title}</span>
              <span class="text-xs text-content-muted">{detail}</span>
            </span>
          </label>
        </div>
        <textarea
          name="note"
          phx-debounce="300"
          maxlength={Detection.note_max_length()}
          aria-label="Note"
          placeholder="Add a note (optional)"
          class="h-16 w-full resize-none rounded border border-line-control border-b-line-strong bg-surface-raised px-2.5 py-2 text-ui/4.5 text-content-strong placeholder:text-content-faint focus:border-primary focus:ring-3 focus:ring-primary/20 focus:outline-none max-sm:text-base"
        >{@dismissing.note}</textarea>
      </form>
      <:note>{render_slot(@note)}</:note>
      <:actions>
        <.button style="primary" type="submit" form={"#{@id}-form"}>Dismiss</.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  @doc "The answers for a detection of `kind`, in the order the dialog lists them."
  @spec options(:flapping | :threshold) :: [{String.t(), String.t(), String.t()}, ...]
  def options(:flapping) do
    [
      {"expected", "Expected change", "It was meant to drop, as when someone worked on it or moved it."},
      {"not_a_problem", "Not a problem", "Nothing was wrong. It was a false alarm."}
    ]
  end

  def options(:threshold) do
    [
      {"expected", "Expected change", "It's meant to read this way for now, as when someone is working on it."},
      {"not_a_problem", "Not a problem", "Nothing was wrong. It was a false alarm."}
    ]
  end
end

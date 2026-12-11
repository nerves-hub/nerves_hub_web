defmodule NervesHubWeb.Components.AnomalyDismissalTest do
  use ExUnit.Case, async: true

  alias NervesHub.Anomalies.Anomaly
  alias NervesHubWeb.Components.AnomalyDismissal

  test "every answer offered stands for a feedback an anomaly can store" do
    feedbacks =
      Enum.map(AnomalyDismissal.options(), fn {value, _title, _detail} ->
        assert {:ok, feedback} = AnomalyDismissal.feedback(value)
        feedback
      end)

    assert Enum.sort(feedbacks) == Enum.sort(Anomaly.feedback())
    assert AnomalyDismissal.feedback("useful") == :error
    assert AnomalyDismissal.feedback(nil) == :error
  end

  test "a change keeps a known answer, and cuts the note" do
    dismissing = %{id: 7, feedback: "expected", note: ""}

    assert %{id: 7, feedback: "not_a_problem", note: "fan swap"} =
             AnomalyDismissal.change(dismissing, %{"feedback" => "not_a_problem", "note" => "fan swap"})

    assert %{feedback: "expected", note: ""} = AnomalyDismissal.change(dismissing, %{"feedback" => "dismissed"})

    long = String.duplicate("a", Anomaly.note_max_length() + 20)
    assert %{note: note} = AnomalyDismissal.change(dismissing, %{"note" => long})
    assert String.length(note) == Anomaly.note_max_length()
  end
end

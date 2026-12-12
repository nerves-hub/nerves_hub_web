defmodule NervesHubWeb.CoreComponentsTest do
  use ExUnit.Case, async: true

  import NervesHubWeb.CoreComponents
  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  defp dot_classes(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("span.rounded-full.inline-block")
    |> LazyHTML.attribute("class")
    |> List.first()
    |> String.split()
  end

  defp input_parts(html) do
    doc = LazyHTML.from_fragment(html)
    classes = doc |> LazyHTML.query("input") |> LazyHTML.attribute("class") |> List.first() |> String.split()

    {classes, LazyHTML.query(doc, "span.lucide-lock--bold")}
  end

  describe "status_dot/1" do
    test "is 8px when the caller sets no size" do
      assigns = %{}

      classes = dot_classes(rendered_to_string(~H|<.status_dot class="bg-status-online" />|))

      assert "size-2" in classes
    end

    test "takes the caller's size in place of the 8px" do
      assigns = %{}

      classes = dot_classes(rendered_to_string(~H|<.status_dot class={["size-1.5", "bg-success"]} />|))

      assert "size-1.5" in classes
      refute "size-2" in classes
    end
  end

  describe "badge/1" do
    test "leads with a 6px dot" do
      assigns = %{}

      html = rendered_to_string(~H|<.badge tone="success" dot>Healthy</.badge>|)
      dot = html |> LazyHTML.from_fragment() |> LazyHTML.query("span > span.rounded-full")

      classes = dot |> LazyHTML.attribute("class") |> List.first() |> String.split()

      assert "size-1.5" in classes
      refute "size-2" in classes
    end
  end

  describe "input/1" do
    test "draws a read-only one muted, with a lock" do
      assigns = %{}

      html = rendered_to_string(~H|<.input name="email" type="email" value="a@b.co" label="Email" readonly />|)
      {classes, lock} = input_parts(html)

      assert "bg-surface-muted" in classes
      assert "border-line-default" in classes
      refute "bg-surface-raised" in classes
      assert Enum.count(lock) == 1
    end

    test "draws one you can type in raised, with no lock" do
      assigns = %{}

      html = rendered_to_string(~H|<.input name="email" type="email" value="a@b.co" label="Email" />|)
      {classes, lock} = input_parts(html)

      assert "bg-surface-raised" in classes
      refute "bg-surface-muted" in classes
      assert Enum.empty?(lock)
    end

    test "keeps the error edge on a read-only one with errors" do
      assigns = %{}

      html =
        rendered_to_string(
          ~H|<.input name="email" type="email" value="a@b.co" label="Email" readonly errors={["is invalid"]} />|
        )

      {classes, _lock} = input_parts(html)

      assert "border-alert" in classes
      refute "border-line-default" in classes
    end
  end
end

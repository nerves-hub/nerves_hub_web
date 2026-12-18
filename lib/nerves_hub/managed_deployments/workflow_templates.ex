defmodule NervesHub.ManagedDeployments.WorkflowTemplates do
  @moduledoc """
  Workflows to start from, in the workflow builder and when a group is made.

  Each is a whole workflow with fixed values, which the person changes in the
  builder rather than answering questions first. A template has a `summary`
  for the builder's gallery and a shorter `brief` for the new-group form.

  No template has a step that covers every device it matches. Such a step
  waits for each of them, offline ones too, and while `Workflows.skip_step/4`
  can skip it, the web UI only offers to skip a step that has failed. So one
  device that never comes back would hold the release there. A step meant for a whole set of devices (a network, a tag)
  covers 80% of them instead, and the last step takes the rest. Most cover a share of the
  group (`match_percent`), so they fit a group of any size. Site by site is
  the exception: it takes the two tags most of the group's devices carry
  (`WorkflowPreview.fleet/1`), leaving out a tag every device has, and isn't
  offered to a group without two.
  """

  alias NervesHub.ManagedDeployments.WorkflowPreview

  @type key :: :canary | :sign_off | :rings | :cellular_last | :site_by_site | :scratch
  @type t :: %{key: key(), name: String.t(), summary: String.t(), brief: String.t(), steps: [map()]}

  @keys [:canary, :sign_off, :rings, :cellular_last, :site_by_site]

  # The share of a whole set of devices a step covers, leaving room for the
  # ones offline as it starts. See the moduledoc.
  @most 80

  @doc "Every template's key, in the order they're offered, without Start from scratch."
  def keys(), do: @keys

  @names %{
    canary: "Canary, then everyone",
    sign_off: "Sign-off before everyone",
    rings: "Rings",
    cellular_last: "Cellular last",
    site_by_site: "Site by site",
    scratch: "Start from scratch"
  }

  @doc "A template's name, for a link to it that doesn't need the group's devices."
  @spec name(key()) :: String.t()
  def name(key), do: Map.fetch!(@names, key)

  @doc """
  The templates `fleet` can use, in the order they're offered, without Start
  from scratch.
  """
  @spec list(WorkflowPreview.fleet()) :: [t()]
  def list(fleet), do: for(key <- @keys, template = get(key, fleet), do: template)

  @doc """
  A template by key, or nil when `fleet` can't use it. Also takes a key as a
  string, as an event or a query string gives it.
  """
  @spec get(key() | String.t(), WorkflowPreview.fleet()) :: t() | nil
  def get(key, fleet) when is_binary(key) do
    case Enum.find([:scratch | @keys], &(Atom.to_string(&1) == key)) do
      nil -> nil
      key -> get(key, fleet)
    end
  end

  def get(:canary, _fleet) do
    %{
      key: :canary,
      name: name(:canary),
      summary: "Update 5% of the group, watch them for a day, then update the rest.",
      brief: "5%, watch them for a day, then the rest.",
      steps: [
        update("Canary 5%", %{"match_percent" => 5}, 5, 1),
        watch("Watch canaries", 24 * 60, 2),
        rest("Remaining devices", 10)
      ]
    }
  end

  def get(:sign_off, _fleet) do
    %{
      key: :sign_off,
      name: name(:sign_off),
      summary: "Update 5% of the group, then wait for someone to approve before the rest.",
      brief: "5%, someone approves, then the rest.",
      steps: [
        update("Canary 5%", %{"match_percent" => 5}, 5, 1),
        sign_off("Sign-off"),
        rest("Remaining devices", 10)
      ]
    }
  end

  def get(:rings, _fleet) do
    %{
      key: :rings,
      name: name(:rings),
      summary: "1% of the group, then 10% of the rest, then everyone, watching between each and approving the last.",
      brief: "1%, then 10%, then everyone after sign-off.",
      steps: [
        update("Ring 1", %{"match_percent" => 1}, 5, 1),
        watch("Watch ring 1", 4 * 60, 1),
        update("Ring 2", %{"match_percent" => 10}, 10, 3),
        watch("Watch ring 2", 24 * 60, 3),
        sign_off("Sign-off"),
        rest("Everyone else", 10)
      ]
    }
  end

  def get(:cellular_last, _fleet) do
    %{
      key: :cellular_last,
      name: name(:cellular_last),
      summary: "Most devices on Wi-Fi or Ethernet first. Cellular ones go last, two at a time, once those went well.",
      brief: "Wi-Fi and Ethernet first, cellular slowly.",
      steps: [
        update("Wi-Fi and Ethernet", %{"network_interfaces" => ["wifi", "ethernet"], "match_percent" => @most}, 20, 5),
        watch("Watch Wi-Fi and Ethernet", 12 * 60, 3),
        rest("Cellular and the rest", 2)
      ]
    }
  end

  def get(:site_by_site, fleet) do
    case biggest_tags(fleet, 2) do
      [first, second] ->
        %{
          key: :site_by_site,
          name: name(:site_by_site),
          summary: "One tag at a time, such as a site or a customer, watching each before the next.",
          brief: "Its two biggest tags, watching each.",
          steps: [
            update(step_name(first), %{"tags" => [first], "match_percent" => @most}, 20, 5),
            watch(step_name("Watch #{first}"), 24 * 60, 3),
            update(step_name(second), %{"tags" => [second], "match_percent" => @most}, 20, 5),
            watch(step_name("Watch #{second}"), 24 * 60, 3),
            rest("The rest", 10)
          ]
        }

      _fewer ->
        nil
    end
  end

  def get(:scratch, _fleet) do
    %{
      key: :scratch,
      name: name(:scratch),
      summary: "One step that updates every device, to build on.",
      brief: "One step that updates every device.",
      steps: [rest("Remaining devices", 10)]
    }
  end

  def get(_key, _fleet), do: nil

  # A step's name takes 50 characters, and a tag can be longer.
  defp step_name(name), do: String.slice(name, 0, 50)

  @doc """
  The `count` tags the most of `fleet`'s devices carry, most first. A tag
  every device carries, such as the one a group matches on, says nothing
  about where a device is, and is left out.
  """
  @spec biggest_tags(WorkflowPreview.fleet(), pos_integer()) :: [String.t()]
  def biggest_tags(%{total: total, buckets: buckets}, count) do
    buckets
    |> Enum.flat_map(fn bucket -> Enum.map(bucket.tags, &{&1, bucket.count}) end)
    |> Enum.reduce(%{}, fn {tag, n}, acc -> Map.update(acc, tag, n, &(&1 + n)) end)
    |> Enum.reject(fn {_tag, n} -> n >= total end)
    |> Enum.sort_by(fn {tag, n} -> {-n, tag} end)
    |> Enum.take(count)
    |> Enum.map(&elem(&1, 0))
  end

  defp update(name, conditions, at_once, failures) do
    %{
      "type" => "update_devices",
      "name" => name,
      "matching_conditions" => conditions,
      "concurrent_updates" => at_once,
      "failure_tolerance" => %{"devices" => failures}
    }
  end

  defp watch(name, minutes, worse) do
    %{
      "type" => "monitor",
      "name" => name,
      "duration_minutes" => minutes,
      "watch" => "all_updated",
      "level" => "unhealthy",
      "compare_to_before" => true,
      "failure_tolerance" => %{"devices" => worse}
    }
  end

  defp sign_off(name), do: %{"type" => "approval_required", "name" => name}

  defp rest(name, at_once), do: %{"type" => "catch_all", "name" => name, "concurrent_updates" => at_once}
end

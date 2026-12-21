defmodule NervesHubWeb.Helpers.DeviceListParams do
  @moduledoc """
  The devices list as its URL describes it (its filters, its sort and how
  the Needs attention tab is narrowed), shared by the list
  (`NervesHubWeb.Live.Devices.Index`) and the device page
  (`NervesHubWeb.Live.Devices.Show`).

  A link from the list to a device carries the list in one `list` param
  (`to_query/1`), so it can't be taken for a param of the device page's own
  tabs. The device page finds the devices before and after its own with it
  (`filter_opts/1`).
  """

  alias NervesHub.Devices.DeviceFiltering
  alias NervesHub.Insights.Outliers
  alias Plug.Conn.Query

  @typedoc "The params of the list's URL, or of a link's `list` param."
  @type params() :: %{optional(String.t()) => term()}

  @doc """
  What the Needs attention tab shows beside its filters: one section's list
  (`section`) in place of the first few of each, and the family of metrics
  Outliers is narrowed to (`family`).

  Anything else, from an old or edited link, is dropped, as the list drops
  any filter it can't use.
  """
  @spec list_view_changes(params()) :: %{optional(String.t()) => String.t()}
  def list_view_changes(params) do
    section = if params["section"] in DeviceFiltering.lists(), do: params["section"]
    family = if params["family"] in Outliers.families(), do: params["family"]

    Map.reject(%{"section" => section, "family" => family}, fn {_key, value} -> is_nil(value) end)
  end

  @doc """
  Adds the section and family of metrics the Needs attention tab is narrowed
  to, each `""` when it isn't, to the options `NervesHub.Devices` lists by.
  """
  @spec list_view_opts(map(), %{:section => String.t(), :family => String.t(), optional(atom()) => term()}) :: map()
  def list_view_opts(opts, %{section: section, family: family}) do
    Map.merge(opts, Map.reject(%{section: section, peers_family: family}, fn {_key, value} -> value == "" end))
  end

  @doc """
  The query a link to a device carries for the list `params` describes, with
  its `?`, or `""` for the list as it opens.

  The page isn't in it: the device after the last one on a page is the first
  one on the next.

  ## Examples

      iex> to_query(%{"platform" => "rpi4", "page_number" => "2", "state" => ""})
      "?list[platform]=rpi4"

      iex> to_query(%{})
      ""
  """
  @spec to_query(params()) :: String.t()
  def to_query(params) do
    list =
      params
      |> DeviceFiltering.filter_changes()
      |> Map.merge(DeviceFiltering.sort_changes(params))
      |> Map.merge(list_view_changes(params))

    if list == %{}, do: "", else: "?" <> Query.encode(%{list: list})
  end

  @doc """
  The options `NervesHub.Devices.filter_query/3` takes for the list `params`
  describes, the list's defaults filling in what they leave out.
  """
  @spec filter_opts(params()) :: map()
  def filter_opts(params) do
    filters = DeviceFiltering.parse_filters(params)
    sort = DeviceFiltering.parse_sort(params)
    view = list_view_changes(params)

    list_view_opts(
      %{
        filters: DeviceFiltering.transform_deployment_filter(filters),
        sort: {String.to_existing_atom(sort.sort_direction), String.to_existing_atom(sort.sort)}
      },
      %{section: view["section"] || "", family: view["family"] || ""}
    )
  end
end

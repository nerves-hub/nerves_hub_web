defmodule NervesHubWeb.Helpers.DeviceListParamsTest do
  use ExUnit.Case, async: true

  alias NervesHubWeb.Helpers.DeviceListParams
  alias Plug.Conn.Query

  describe "to_query/1" do
    test "is empty for the list as it opens" do
      assert DeviceListParams.to_query(%{}) == ""
      assert DeviceListParams.to_query(%{"state" => "", "sort" => "identifier", "sort_direction" => "asc"}) == ""
    end

    test "carries the filters, sort and section, but not the page or anything that isn't the list's" do
      params = %{
        "state" => "attention",
        "section" => "unusual",
        "sort_direction" => "desc",
        "page_number" => "3",
        "page_size" => "50",
        "org_name" => "acme",
        "family" => "nonsense"
      }

      assert "?" <> query = DeviceListParams.to_query(params)

      assert Query.decode(query) == %{
               "list" => %{"state" => "attention", "section" => "unusual", "sort_direction" => "desc"}
             }
    end

    test "gives the same options back once it has been through a URL" do
      params = %{"tags" => "a&b, c=d", "deployment_id" => "-1", "reason" => "peers", "family" => "cpu"}
      "?" <> query = DeviceListParams.to_query(params)

      assert DeviceListParams.filter_opts(Query.decode(query)["list"]) == DeviceListParams.filter_opts(params)
    end
  end

  describe "filter_opts/1" do
    test "fills in the list's defaults" do
      assert %{sort: {:asc, :identifier}, filters: filters} = opts = DeviceListParams.filter_opts(%{})
      assert filters.display_deleted == "exclude"
      refute Map.has_key?(opts, :section)
      refute Map.has_key?(opts, :peers_family)
    end

    test "falls back to the defaults for values the list can't use" do
      params = %{"sort" => "nonsense", "section" => %{"a" => "b"}, "platform" => ["rpi4"]}

      assert DeviceListParams.filter_opts(params) == DeviceListParams.filter_opts(%{})
    end
  end
end

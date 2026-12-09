defmodule NervesHubWeb.API.ErrorGroupControllerTest do
  # Not async: these tests read and write the AnalyticsRepo (ClickHouse), which
  # has no sandbox, and one of them toggles the global :analytics_enabled.
  use NervesHubWeb.APIConnCase, async: false

  import NervesHubWeb.APISpecAssertions

  alias NervesHub.Analytics.Buffer
  alias NervesHub.AnalyticsRepo
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices
  alias NervesHub.ErrorReports
  alias NervesHub.ErrorReports.ErrorGroup
  alias NervesHub.ErrorReports.ErrorReport
  alias NervesHub.ErrorReports.GroupBuffer

  setup %{product: product} do
    {:ok, device} = Devices.create_device(product, %{identifier: "device-1234", tags: ["test"]})
    settle()
    AnalyticsRepo.query!("TRUNCATE TABLE device_error_reports")

    on_exit(fn ->
      :ok = Buffer.flush(ErrorReport)
      AnalyticsRepo.query!("TRUNCATE TABLE device_error_reports")
    end)

    [device: device]
  end

  defp settle() do
    :ok = Buffer.flush(ErrorReport)
    :ok = GroupBuffer.flush()
  end

  defp record(device, attrs) do
    info = %DeviceInfo{
      device_id: device.id,
      device_identifier: device.identifier,
      org_id: device.org_id,
      product_id: device.product_id
    }

    report =
      Map.merge(
        %{
          "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
          "kind" => "error",
          "reason" => "** (RuntimeError) boom",
          "frames" => [%{"module" => "MyApp.Worker", "function" => "run/0", "file" => "w.ex", "line" => 3}]
        },
        attrs
      )

    {:ok, 1} = ErrorReports.record_batch(info, [report])
    settle()
  end

  defp ago(seconds), do: DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.to_iso8601()

  defp errors_url(org, product, rest \\ ""), do: "/api/orgs/#{org.name}/products/#{product.name}/errors#{rest}"

  defp reasons(body), do: Enum.map(body["data"], & &1["reason"])

  defp only_id(conn, org, product) do
    [%{"id" => id}] = conn |> get(errors_url(org, product)) |> json_response(200) |> Map.fetch!("data")
    id
  end

  describe "index" do
    test "is empty for a product with no errors", %{conn: conn, org: org, product: product} do
      body = conn |> get(errors_url(org, product)) |> assert_documented_response() |> json_response(200)

      assert body["data"] == []
      assert body["pagination"]["total_entries"] == 0
    end

    test "lists one entry per error, most recently seen first", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      record(device, %{"reason" => "older", "timestamp" => ago(60)})
      record(device, %{"reason" => "newer"})
      record(device, %{"reason" => "newer"})

      body = conn |> get(errors_url(org, product)) |> assert_documented_response() |> json_response(200)

      assert reasons(body) == ["newer", "older"]
      assert [%{"occurrence_count" => 2, "status" => "unresolved", "regressed_at" => nil} = group, _] = body["data"]
      assert group["top_frame"]["module"] == "MyApp.Worker"
    end

    test "filters by status and search, sorts by count and paginates", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      record(device, %{"reason" => "alpha", "timestamp" => ago(60)})
      record(device, %{"reason" => "alpha", "timestamp" => ago(50)})
      record(device, %{"reason" => "beta"})

      by_count = conn |> get(errors_url(org, product, "?sort=count")) |> json_response(200)
      assert reasons(by_count) == ["alpha", "beta"]

      found = conn |> get(errors_url(org, product, "?search=bet")) |> json_response(200)
      assert reasons(found) == ["beta"]

      resolved = conn |> get(errors_url(org, product, "?status=resolved")) |> json_response(200)
      assert resolved["data"] == []

      second =
        conn |> get(errors_url(org, product, "?pagination[page_size]=1&pagination[page]=2")) |> json_response(200)

      assert reasons(second) == ["alpha"]
      assert second["pagination"]["total_pages"] == 2
    end

    test "refuses unusable query parameters", %{conn: conn, org: org, product: product} do
      for query <- ["?status=open", "?sort=name", "?search[a]=b", "?pagination[page]=0"] do
        conn |> get(errors_url(org, product, query)) |> assert_documented_response() |> json_response(422)
      end
    end

    test "is refused for a user outside the organization", %{conn2: conn2, org: org, product: product} do
      assert_error_sent(404, fn -> get(conn2, errors_url(org, product)) end)
    end
  end

  describe "show" do
    test "returns the error, its devices and latest occurrence", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      record(device, %{"timestamp" => ago(60), "message" => "first"})
      record(device, %{"message" => "second", "context" => %{"free_heap" => "42000"}})
      id = only_id(conn, org, product)

      data =
        conn
        |> get(errors_url(org, product, "/#{id}"))
        |> assert_documented_response()
        |> json_response(200)
        |> Map.get("data")

      assert data["affected_device_count"] == 1
      assert [%{"identifier" => "device-1234", "occurrence_count" => 2}] = data["affected_devices"]
      assert data["latest_occurrence"]["message"] == "second"
      assert data["latest_occurrence"]["device_identifier"] == "device-1234"
      assert data["latest_occurrence"]["context"]["free_heap"] == "42000"
      assert [%{"module" => "MyApp.Worker"}] = data["latest_occurrence"]["frames"]
    end

    test "names the firmware a resolved error was fixed in, like the other firmware fields", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      record(device, %{"message" => "fixed"})
      id = only_id(conn, org, product)
      group = NervesHub.Repo.get!(ErrorGroup, id)
      {:ok, _resolved} = ErrorReports.resolve(group, user, "a-firmware-uuid")

      data =
        conn
        |> get(errors_url(org, product, "/#{id}"))
        |> assert_documented_response()
        |> json_response(200)
        |> Map.get("data")

      # The product has no firmware with that UUID, so no version, as for the others.
      assert data["resolved_in_firmware"] == %{"uuid" => "a-firmware-uuid", "version" => nil}
      refute Map.has_key?(data, "resolved_in_firmware_uuid")
    end

    test "has no latest occurrence once they have aged out", %{conn: conn, org: org, product: product, device: device} do
      record(device, %{})
      id = only_id(conn, org, product)
      AnalyticsRepo.query!("TRUNCATE TABLE device_error_reports")

      data = conn |> get(errors_url(org, product, "/#{id}")) |> json_response(200) |> Map.get("data")

      assert data["latest_occurrence"] == nil
      assert data["affected_devices"] == []
      assert data["occurrence_count"] == 1
    end

    test "is not found for another product's error or a bad id", %{
      conn: conn,
      org: org,
      product: product,
      user: user,
      device: device
    } do
      record(device, %{})
      id = only_id(conn, org, product)
      other = NervesHub.Fixtures.product_fixture(user, org, %{name: "other"})

      assert_error_sent(404, fn -> get(conn, errors_url(org, other, "/#{id}")) end)

      for bad <- ["abc", "0", "99999999999999999999"] do
        assert conn |> get(errors_url(org, product, "/#{bad}")) |> json_response(404)
      end
    end

    test "needs the analytics database", %{conn: conn, org: org, product: product, device: device} do
      record(device, %{})
      id = only_id(conn, org, product)
      previous = Application.get_env(:nerves_hub, :analytics_enabled)
      Application.put_env(:nerves_hub, :analytics_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :analytics_enabled, previous) end)

      body = conn |> get(errors_url(org, product, "/#{id}")) |> assert_documented_response() |> json_response(501)
      assert body["errors"]["detail"] =~ "error occurrences"
      assert conn |> get(errors_url(org, product)) |> json_response(200)
    end
  end

  describe "occurrences" do
    test "pages back through the occurrences, newest first", %{conn: conn, org: org, product: product, device: device} do
      record(device, %{"timestamp" => ago(60), "message" => "first"})
      record(device, %{"message" => "second"})
      id = only_id(conn, org, product)

      body =
        conn
        |> get(errors_url(org, product, "/#{id}/occurrences?limit=1"))
        |> assert_documented_response()
        |> json_response(200)

      assert [%{"message" => "second", "timestamp" => timestamp}] = body["data"]

      older =
        conn
        |> get(errors_url(org, product, "/#{id}/occurrences?before=#{URI.encode_www_form(timestamp)}"))
        |> json_response(200)

      assert [%{"message" => "first"}] = older["data"]
    end

    test "pages with an offset when occurrences share a timestamp", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      # The same instant, to the microsecond, as a device batching reports sends it.
      same = DateTime.utc_now() |> DateTime.add(-60) |> Map.put(:microsecond, {0, 6}) |> DateTime.to_iso8601()

      for message <- ~w(a b c), do: record(device, %{"timestamp" => same, "message" => message})
      id = only_id(conn, org, product)

      page = fn offset ->
        conn
        |> get(errors_url(org, product, "/#{id}/occurrences?limit=2&offset=#{offset}"))
        |> assert_documented_response()
        |> json_response(200)
        |> Map.fetch!("data")
      end

      messages = Enum.map(page.(0) ++ page.(2), & &1["message"])

      # Every occurrence once, in the tiebreaker order, whatever ClickHouse reads first.
      assert messages == ~w(a b c)
      assert page.(3) == []
    end

    test "refuses unusable query parameters", %{conn: conn, org: org, product: product, device: device} do
      record(device, %{})
      id = only_id(conn, org, product)

      for query <- ["?limit=0", "?limit=101", "?limit=x", "?before=yesterday", "?offset=-1", "?offset=x"] do
        conn
        |> get(errors_url(org, product, "/#{id}/occurrences#{query}"))
        |> assert_documented_response()
        |> json_response(422)
      end
    end
  end
end

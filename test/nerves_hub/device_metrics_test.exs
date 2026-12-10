defmodule NervesHub.DeviceMetricsTest do
  # Not async: `record/3` writes ClickHouse through the shared
  # `NervesHub.Analytics.Buffer`, and these tests truncate the table and flush
  # the buffer to read back what they just wrote.
  use NervesHub.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias NervesHub.Analytics.Buffer
  alias NervesHub.AnalyticsRepo
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.DeviceMetric
  alias NervesHub.Devices.DeviceMetricKey
  alias NervesHub.Devices.MetricKeys
  alias NervesHub.Devices.Metrics
  alias NervesHub.Fixtures
  alias NervesHub.Products.Notification

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    product2 = Fixtures.product_fixture(user, org, %{name: "Second product"})
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)
    device2 = Fixtures.device_fixture(org, product2, firmware)

    AnalyticsRepo.query!("TRUNCATE TABLE device_metrics")
    on_exit(fn -> AnalyticsRepo.query!("TRUNCATE TABLE device_metrics") end)

    {:ok,
     %{
       device: device,
       device2: device2,
       device_info: device_info(device),
       device_info2: device_info(device2),
       product: product,
       product2: product2
     }}
  end

  describe "record/3" do
    test "stores one ClickHouse row per reading, scoped to the org and product", %{
      device: device,
      device_info: device_info
    } do
      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 41.5, "mem_used_percent" => 30})
      assert map_size(stored) == 2

      assert [cpu, mem] = analytics_rows(device)

      assert cpu.key == "cpu_temp"
      assert cpu.value == 41.5
      assert cpu.org_id == device.org_id
      assert cpu.product_id == device.product_id
      assert cpu.device_id == device.id

      assert mem.key == "mem_used_percent"
      # Integers arrive as integers from a device and are stored as floats.
      assert mem.value == 30.0
    end

    test "shares one timestamp across the readings in a report", %{device: device, device_info: device_info} do
      timestamp = DateTime.truncate(DateTime.utc_now(), :microsecond)

      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 1.0, "load_1min" => 2.0}, timestamp)
      assert map_size(stored) == 2

      assert [%{timestamp: ^timestamp}, %{timestamp: ^timestamp}] = analytics_rows(device)
    end

    test "an empty report stores nothing", %{device: device, device_info: device_info} do
      assert Metrics.record(device_info, %{}) == {:ok, %{}}

      assert analytics_rows(device) == []
      assert Metrics.get_latest_metric_set(device.id) == %{}
    end

    test "records the firmware the device was running", %{device: device, device_info: device_info} do
      device_info = %{device_info | firmware_metadata: %{uuid: "abc-123"}}

      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 41.5})
      assert map_size(stored) == 1

      assert [%{firmware_uuid: "abc-123"}] = analytics_rows(device)
    end

    test "a device that has reported no firmware metadata gets an empty string", %{
      device: device,
      device_info: device_info
    } do
      assert {:ok, stored} = Metrics.record(%{device_info | firmware_metadata: nil}, %{"cpu_temp" => 41.5})
      assert map_size(stored) == 1

      assert [%{firmware_uuid: ""}] = analytics_rows(device)
    end

    test "readings keep the firmware they were taken under, not the newest one", %{
      device: device,
      device_info: device_info
    } do
      before_update = %{device_info | firmware_metadata: %{uuid: "1.3.0-uuid"}}
      after_update = %{device_info | firmware_metadata: %{uuid: "1.4.0-uuid"}}

      assert {:ok, stored} = Metrics.record(before_update, %{"mem_used_percent" => 30}, at(-120))
      assert map_size(stored) == 1
      assert {:ok, stored} = Metrics.record(after_update, %{"mem_used_percent" => 55}, at(-60))
      assert map_size(stored) == 1

      # What the whole column is for: the same metric, split by release.
      assert [%{value: 30.0, firmware_uuid: "1.3.0-uuid"}, %{value: 55.0, firmware_uuid: "1.4.0-uuid"}] =
               analytics_rows(device)
    end

    test "an older report does not move the latest set backwards", %{device: device, device_info: device_info} do
      now = DateTime.utc_now()

      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 42}, now)
      assert map_size(stored) == 1
      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 1}, DateTime.add(now, -60, :second))
      assert map_size(stored) == 1

      # A batch can carry readings older than ones already stored -- a device
      # that buffered across a disconnect sends them on reconnect -- and the
      # last message to arrive is not necessarily the latest reading.
      assert Metrics.get_latest_metric_set(device.id)["cpu_temp"] == 42.0

      # Both are still in the history; only the latest set is guarded.
      assert [%{value: 1.0}, %{value: 42.0}] = analytics_rows(device)
    end

    test "a newer report does move it", %{device: device, device_info: device_info} do
      now = DateTime.utc_now()

      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 42}, DateTime.add(now, -60, :second))
      assert map_size(stored) == 1
      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 43}, now)
      assert map_size(stored) == 1

      assert Metrics.get_latest_metric_set(device.id)["cpu_temp"] == 43.0
    end

    test "strips spaces from metric names", %{device: device, device_info: device_info} do
      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_ temp" => 42})
      assert map_size(stored) == 1

      assert [%{key: "cpu_temp"}] = analytics_rows(device)
    end

    test "drops readings that are not numbers, and keeps the rest", %{device: device, device_info: device_info} do
      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 42, "uptime" => "a while"})
      assert map_size(stored) == 1

      assert [%{key: "cpu_temp"}] = analytics_rows(device)
    end
  end

  describe "record/3 with metric names that are too long" do
    # The notification throttle refills as time passes. Held, each test says
    # how far apart its reports were, rather than leaving it to how long the
    # test took.
    setup :freeze_rate_limit_clock

    setup do
      %{long_key: String.duplicate("x", Metrics.max_key_bytes() + 1)}
    end

    test "drops the reading and keeps its neighbours", %{
      device: device,
      device_info: device_info,
      long_key: long_key
    } do
      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 42, long_key => 1})
      assert map_size(stored) == 1

      assert [%{key: "cpu_temp"}] = analytics_rows(device)
    end

    test "keeps a name of exactly the maximum length", %{device: device, device_info: device_info} do
      key = String.duplicate("x", Metrics.max_key_bytes())

      assert {:ok, stored} = Metrics.record(device_info, %{key => 1})
      assert map_size(stored) == 1

      assert [%{key: ^key}] = analytics_rows(device)
    end

    test "raises a notification naming the device and the offending metric", %{
      device: device,
      device_info: device_info,
      product: product,
      long_key: long_key
    } do
      assert Metrics.record(device_info, %{long_key => 1}) == {:ok, %{}}

      assert [notification] = notifications(product)
      assert notification.level == :warning
      assert notification.title == "A device reported metric names too long to store."
      assert notification.message =~ device.identifier
      assert notification.metadata["example_key"] == long_key
      assert notification.metadata["count"] == 1
    end

    test "stores the example name cut by bytes, however few graphemes it is", %{
      device_info: device_info,
      product: product
    } do
      # One grapheme: a letter and 1,000 combining accents, two bytes each.
      key = "a" <> String.duplicate("\u0301", 1000)

      assert Metrics.record(device_info, %{key => 1}) == {:ok, %{}}

      assert [notification] = notifications(product)
      example = notification.metadata["example_key"]
      assert byte_size(example) <= 256
      assert String.valid?(example)
      assert String.starts_with?(key, example)
      assert byte_size(notification.message) < 1000
    end

    test "a device repeating itself is raised once a minute, not once a report", %{
      device_info: device_info,
      product: product,
      long_key: long_key
    } do
      start = System.system_time(:millisecond)

      set_rate_limit_clock(start)
      assert Metrics.record(device_info, %{long_key => 1}) == {:ok, %{}}
      assert [%{occurrence_count: 1}] = notifications(product)

      # Throttled per device, so a report inside the minute does not even reach
      # the upsert that would bump the count.
      set_rate_limit_clock(start + to_timeout(second: 59))
      assert Metrics.record(device_info, %{long_key => 1}) == {:ok, %{}}
      assert [%{occurrence_count: 1}] = notifications(product)

      set_rate_limit_clock(start + to_timeout(minute: 1))
      assert Metrics.record(device_info, %{long_key => 1}) == {:ok, %{}}
      assert [%{occurrence_count: 2}] = notifications(product)
    end

    test "one noisy device does not silence another", %{
      device_info: device_info,
      device_info2: device_info2,
      product: product,
      product2: product2,
      long_key: long_key
    } do
      assert Metrics.record(device_info, %{long_key => 1}) == {:ok, %{}}
      assert Metrics.record(device_info2, %{long_key => 1}) == {:ok, %{}}

      assert [_] = notifications(product)
      assert [_] = notifications(product2)
    end
  end

  describe "record/3 with too many metrics" do
    setup do
      max_keys = Metrics.max_keys_per_report()

      # Names that sort in the order they are numbered, so the test can say
      # which readings survive.
      metrics = Map.new(1..(max_keys + 3), &{"metric_#{String.pad_leading(to_string(&1), 3, "0")}", &1 * 1.0})

      %{max_keys: max_keys, metrics: metrics}
    end

    test "keeps the maximum, in sorted order", %{
      device: device,
      device_info: device_info,
      max_keys: max_keys,
      metrics: metrics
    } do
      assert {:ok, stored} = Metrics.record(device_info, metrics)
      assert map_size(stored) == max_keys

      stored = device |> analytics_rows() |> Enum.map(& &1.key)

      assert stored == metrics |> Map.keys() |> Enum.sort() |> Enum.take(max_keys)
    end

    test "raises a notification saying how many were sent", %{
      device: device,
      device_info: device_info,
      product: product,
      max_keys: max_keys,
      metrics: metrics
    } do
      assert {:ok, stored} = Metrics.record(device_info, metrics)
      assert map_size(stored) == max_keys

      assert [notification] = notifications(product)
      assert notification.level == :warning
      assert notification.title == "A device reported more metrics than NervesHub stores."
      assert notification.message =~ device.identifier
      assert notification.metadata["reported"] == max_keys + 3
      assert notification.metadata["max_keys"] == max_keys
    end

    test "the cap is configurable", %{device: device, device_info: device_info, metrics: metrics} do
      previous = Application.get_env(:nerves_hub, :device_metrics)
      Application.put_env(:nerves_hub, :device_metrics, max_keys_per_report: 2)
      on_exit(fn -> Application.put_env(:nerves_hub, :device_metrics, previous) end)

      assert Metrics.max_keys_per_report() == 2
      assert {:ok, stored} = Metrics.record(device_info, metrics)
      assert map_size(stored) == 2
      assert length(analytics_rows(device)) == 2
    end
  end

  describe "record/3 with more metric names over time than a device may hold" do
    setup do
      previous = Application.get_env(:nerves_hub, :device_metrics)
      Application.put_env(:nerves_hub, :device_metrics, max_keys_per_device: 3)
      on_exit(fn -> Application.put_env(:nerves_hub, :device_metrics, previous) end)

      :ok
    end

    test "a device under its limit has every name stored", %{device: device, device_info: device_info} do
      assert {:ok, stored} = Metrics.record(device_info, %{"fps" => 60, "rssi" => -70}, at(-60))
      assert map_size(stored) == 2
      assert {:ok, stored} = Metrics.record(device_info, %{"fps" => 59, "rssi" => -71, "board_temp" => 40})
      assert map_size(stored) == 3

      assert stored_names(device) == ["board_temp", "fps", "rssi"]
      assert held_names(device) == ["board_temp", "fps", "rssi"]
    end

    test "the default names never count towards it", %{device: device, device_info: device_info} do
      defaults = Map.new(Metrics.default_metrics(), &{&1, 1.0})

      assert {:ok, stored} = Metrics.record(device_info, Map.merge(defaults, %{"a" => 1, "b" => 2, "c" => 3}))
      assert map_size(stored) == 14

      assert held_names(device) == ["a", "b", "c"]
    end

    test "a device reporting only default names keeps no names", %{device: device, device_info: device_info} do
      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 41.5, "mem_used_percent" => 30})
      assert map_size(stored) == 2

      assert held_names(device) == []
    end

    test "a device at its limit keeps storing the names it holds and drops new ones", %{
      device: device,
      device_info: device_info
    } do
      assert {:ok, stored} = Metrics.record(device_info, %{"a" => 1, "b" => 2, "c" => 3}, at(-120))
      assert map_size(stored) == 3

      capture_log(fn ->
        assert {:ok, stored} =
                 Metrics.record(device_info, %{"a" => 1, "b" => 2, "c" => 3, "d" => 4, "cpu_temp" => 40}, at(-60))

        assert Map.keys(stored) == ["a", "b", "c", "cpu_temp"]
      end)

      assert {:ok, stored} = Metrics.record(device_info, %{"a" => 1})
      assert map_size(stored) == 1

      assert stored_names(device) == ["a", "b", "c", "cpu_temp"]
      assert held_names(device) == ["a", "b", "c"]
      refute Map.has_key?(Metrics.get_latest_metric_set(device.id), "d")
    end

    test "new names it has room for are taken in sorted order", %{device: device, device_info: device_info} do
      assert {:ok, stored} = Metrics.record(device_info, %{"m" => 1}, at(-60))
      assert map_size(stored) == 1

      capture_log(fn ->
        assert {:ok, stored} = Metrics.record(device_info, %{"z" => 1, "y" => 2, "x" => 3, "w" => 4})
        assert map_size(stored) == 2
      end)

      assert held_names(device) == ["m", "w", "x"]
    end

    test "dropped names are logged once an hour, not once a report", %{device: device, device_info: device_info} do
      start = System.system_time(:millisecond)
      assert {:ok, stored} = Metrics.record(device_info, %{"a" => 1, "b" => 2, "c" => 3})
      assert map_size(stored) == 3

      set_rate_limit_clock(start)
      log = capture_log(fn -> Metrics.record(device_info, %{"d" => 4, "e" => 5}) end)

      assert log =~ "device #{device.id} in product #{device.product_id} holds its limit of 3 metric names"
      assert log =~ ~s(2 new ones were not stored, such as "d")

      set_rate_limit_clock(start + to_timeout(minute: 59))
      assert capture_log(fn -> Metrics.record(device_info, %{"d" => 4}) end) == ""

      set_rate_limit_clock(start + to_timeout(hour: 1))
      assert capture_log(fn -> Metrics.record(device_info, %{"d" => 4}) end) =~ "holds its limit"
    end

    test "the limit holds on a node that has not seen the device", %{device: device, device_info: device_info} do
      assert {:ok, stored} = Metrics.record(device_info, %{"a" => 1, "b" => 2, "c" => 3})
      assert map_size(stored) == 3

      :ok = MetricKeys.Cache.delete(device.id)

      capture_log(fn ->
        assert {:ok, stored} = Metrics.record(device_info, %{"a" => 1, "d" => 4})
        assert map_size(stored) == 1
      end)

      assert held_names(device) == ["a", "b", "c"]
    end

    test "a name gives its place back once the device has gone 30 days without it", %{
      device: device,
      device_info: device_info
    } do
      today = Date.utc_today()
      retention = MetricKeys.retention_days()

      hold(device, "expired", Date.add(today, -(retention + 1)))
      hold(device, "oldest_kept", Date.add(today, -retention))
      hold(device, "recent", today)

      assert {:ok, stored} = Metrics.record(device_info, %{"new" => 1})
      assert map_size(stored) == 1

      # The expired row goes the next time the device's names are read.
      assert held_names(device) == ["new", "oldest_kept", "recent"]
    end

    test "a name the device holds is dated again on the first report of a day", %{
      device: device,
      device_info: device_info
    } do
      today = Date.utc_today()
      hold(device, "fps", Date.add(today, -3))

      assert {:ok, stored} = Metrics.record(device_info, %{"fps" => 60})
      assert map_size(stored) == 1

      assert [%{key: "fps", last_reported_on: ^today}] = Repo.all(where(DeviceMetricKey, device_id: ^device.id))
    end

    test "each device has a limit of its own", %{device: device, device_info: device_info, device_info2: device_info2} do
      assert {:ok, stored} = Metrics.record(device_info, %{"a" => 1, "b" => 2, "c" => 3})
      assert map_size(stored) == 3
      assert {:ok, stored} = Metrics.record(device_info2, %{"d" => 1, "e" => 2, "f" => 3})
      assert map_size(stored) == 3

      assert held_names(device) == ["a", "b", "c"]
    end

    test "returns what it stored, without the names the device had no room for", %{device_info: device_info} do
      assert {:ok, stored} = Metrics.record(device_info, %{"a" => 1, "b" => 2, "c" => 3})
      assert map_size(stored) == 3

      {result, _log} = with_log(fn -> Metrics.record(device_info, %{"a" => 1, "d" => 4, "cpu_temp" => 40}) end)

      assert result == {:ok, %{"a" => 1.0, "cpu_temp" => 40.0}}
    end
  end

  describe "get_device_metrics_by_key/3" do
    test "returns only the given device's readings of that key", %{
      device: device,
      device_info: device_info,
      device_info2: device_info2
    } do
      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 42, "load_1min" => 1.0})
      assert map_size(stored) == 2
      assert {:ok, stored} = Metrics.record(device_info2, %{"cpu_temp" => 43})
      assert map_size(stored) == 1

      :ok = Buffer.flush(DeviceMetric)

      assert [%{value: 42.0}] = Metrics.get_device_metrics_by_key(device, "cpu_temp", {"hour", 1})
    end

    test "excludes readings older than the time frame", %{device: device, device_info: device_info} do
      long_ago = DateTime.add(DateTime.utc_now(), -2, :hour)

      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 42}, long_ago)
      assert map_size(stored) == 1
      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 43})
      assert map_size(stored) == 1

      :ok = Buffer.flush(DeviceMetric)

      assert [%{value: 43.0}] = Metrics.get_device_metrics_by_key(device, "cpu_temp", {"hour", 1})
      assert [%{value: 42.0}, %{value: 43.0}] = Metrics.get_device_metrics_by_key(device, "cpu_temp", {"day", 1})
    end

    test "returns an empty list when nothing has been reported", %{device: device} do
      assert [] = Metrics.get_device_metrics_by_key(device, "cpu_temp", {"hour", 1})
    end

    test "returns an empty list where the deployment has no ClickHouse", %{
      device: device,
      device_info: device_info
    } do
      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 42})
      assert map_size(stored) == 1
      :ok = Buffer.flush(DeviceMetric)

      Application.put_env(:nerves_hub, :analytics_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :analytics_enabled, true) end)

      assert [] = Metrics.get_device_metrics_by_key(device, "cpu_temp", {"hour", 1})

      # The latest set is PostgreSQL, so the device page still has numbers.
      assert Metrics.get_latest_metric_set(device.id)["cpu_temp"] == 42.0
    end
  end

  describe "get_latest_metric_set/1" do
    test "returns an empty map when nothing has been reported", %{device: device} do
      assert Metrics.get_latest_metric_set(device.id) == %{}
    end

    test "returns the most recent reading of every key, with its timestamp", %{
      device: device,
      device_info: device_info
    } do
      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 55.0, "mem_used_percent" => 30.0})
      assert map_size(stored) == 2

      result = Metrics.get_latest_metric_set(device.id)

      assert result["cpu_temp"] == 55.0
      assert result["mem_used_percent"] == 30.0
      assert Map.has_key?(result, "timestamp")
    end
  end

  describe "distinct_keys/1" do
    test "returns sorted distinct keys for devices in the product", %{
      device_info: device_info,
      product: product
    } do
      assert {:ok, stored} = Metrics.record(device_info, %{"mem_used_percent" => 30, "cpu_temp" => 42})
      assert map_size(stored) == 2

      assert Metrics.distinct_keys(product.id) == ["cpu_temp", "mem_used_percent"]
    end

    test "reflects what devices report now, not everything they ever reported", %{
      device_info: device_info,
      product: product
    } do
      assert {:ok, stored} = Metrics.record(device_info, %{"cpu_temp" => 42})
      assert map_size(stored) == 1
      assert {:ok, stored} = Metrics.record(device_info, %{"mem_used_percent" => 30})
      assert map_size(stored) == 1

      # A report replaces the device's latest set, so a metric the firmware has
      # stopped collecting stops being offered in the autosuggest list.
      assert Metrics.distinct_keys(product.id) == ["mem_used_percent"]
    end

    test "excludes keys from devices in other products", %{device_info2: device_info2, product: product} do
      assert {:ok, stored} = Metrics.record(device_info2, %{"cpu_temp" => 42})
      assert map_size(stored) == 1

      assert Metrics.distinct_keys(product.id) == []
    end
  end

  defp device_info(device) do
    %DeviceInfo{
      device_id: device.id,
      device_identifier: device.identifier,
      org_id: device.org_id,
      product_id: device.product_id
    }
  end

  defp at(seconds_ago), do: DateTime.add(DateTime.utc_now(), seconds_ago, :second)

  # Everything buffered before this call is readable when it returns.
  defp analytics_rows(device) do
    :ok = Buffer.flush(DeviceMetric)

    DeviceMetric
    |> where(device_id: ^device.id)
    |> order_by(asc: :key, asc: :timestamp)
    |> AnalyticsRepo.all()
  end

  # Every name the device has a reading of, once each.
  defp stored_names(device) do
    device |> analytics_rows() |> Enum.map(& &1.key) |> Enum.uniq()
  end

  # The names the device holds a place for, as the table has them.
  defp held_names(device) do
    DeviceMetricKey
    |> where(device_id: ^device.id)
    |> select([k], k.key)
    |> order_by(asc: :key)
    |> Repo.all()
  end

  defp hold(device, name, last_reported_on) do
    Repo.insert!(%DeviceMetricKey{device_id: device.id, key: name, last_reported_on: last_reported_on})
  end

  defp notifications(product) do
    Notification
    |> where(product_id: ^product.id)
    |> order_by(asc: :event_key)
    |> Repo.all()
  end

  # The notification throttle is a Hammer token bucket, which reads the time
  # from `System.system_time(:millisecond)` and nowhere else. Setting that, in
  # this process only, says exactly how far apart two reports were, so the test
  # does not depend on when it runs or how long it takes.
  defp set_rate_limit_clock(millisecond) do
    Mimic.stub(System, :system_time, fn
      :millisecond -> millisecond
      unit -> Mimic.call_original(System, :system_time, [unit])
    end)
  end
end

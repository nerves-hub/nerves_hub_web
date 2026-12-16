defmodule NervesHub.Devices.AlarmsTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Alarms
  alias NervesHub.Devices.DeviceAlarm
  alias NervesHub.Fixtures

  setup do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user)
    firmware = Fixtures.firmware_fixture(org_key, product)
    device = Fixtures.device_fixture(org, product, firmware)

    info = %DeviceInfo{device_id: device.id, product_id: product.id, org_id: org.id}

    %{org: org, product: product, firmware: firmware, device: device, info: info}
  end

  defp stored(device) do
    DeviceAlarm
    |> where(device_id: ^device.id)
    |> order_by([a], asc: a.alarm)
    |> Repo.all()
  end

  describe "sync/3" do
    test "raises the alarms a report carries", %{device: device, info: info} do
      :ok = Alarms.sync(info, %{"HighTemp" => "too hot", "LowDisk" => "nearly full"})

      assert [%{alarm: "HighTemp", description: "too hot"}, %{alarm: "LowDisk"}] = stored(device)
    end

    test "keeps raised_at across re-reports of the same alarm", %{device: device, info: info} do
      earlier = DateTime.add(DateTime.utc_now(), -30, :minute)

      :ok = Alarms.sync(info, %{"HighTemp" => "too hot"}, earlier)
      [%{raised_at: raised_at}] = stored(device)

      # The device re-asserts its whole alarm set on every report; the episode
      # started when it was first seen, not when it was last mentioned.
      :ok = Alarms.sync(info, %{"HighTemp" => "still too hot"}, DateTime.utc_now())

      assert [%{raised_at: ^raised_at, description: "still too hot"}] = stored(device)
    end

    test "resolves an alarm the report no longer carries", %{device: device, info: info} do
      :ok = Alarms.sync(info, %{"HighTemp" => "too hot", "LowDisk" => "nearly full"})
      :ok = Alarms.sync(info, %{"LowDisk" => "nearly full"})

      assert [%{alarm: "LowDisk"}] = stored(device)
    end

    test "an empty report resolves everything", %{device: device, info: info} do
      :ok = Alarms.sync(info, %{"HighTemp" => "too hot"})
      :ok = Alarms.sync(info, %{})

      assert stored(device) == []
    end

    test "strips the Elixir. prefix the alarm handler carries", %{device: device, info: info} do
      :ok = Alarms.sync(info, %{"Elixir.MyApp.HighTemp" => "too hot"})

      assert [%{alarm: "MyApp.HighTemp"}] = stored(device)
    end

    test "ignores entries that are not usable alarms", %{device: device, info: info} do
      :ok = Alarms.sync(info, %{"Elixir." => "empty once stripped", "Real" => "kept"})

      assert [%{alarm: "Real"}] = stored(device)
    end

    test "drops a name too long for the column, and keeps the rest", %{device: device, info: info} do
      :ok = Alarms.sync(info, %{String.duplicate("a", 256) => "too long", "Real" => "kept"})

      assert [%{alarm: "Real"}] = stored(device)
    end

    test "coerces a non-string description", %{device: device, info: info} do
      :ok = Alarms.sync(info, %{"HighTemp" => %{"celsius" => 91}})

      assert [%{description: description}] = stored(device)
      assert description =~ "celsius"
    end

    test "a non-map payload leaves the device alone", %{device: device, info: info} do
      :ok = Alarms.sync(info, %{"HighTemp" => "too hot"})
      :ok = Alarms.sync(info, "not a map")

      # A list in particular: it is not a snapshot, and must not resolve
      # everything as an empty set would.
      :ok = Alarms.sync(info, ["HighTemp"])
      :ok = Alarms.sync(info, [])

      assert [%{alarm: "HighTemp"}] = stored(device)
    end

    test "drops a name longer than the column in characters, however few graphemes", %{
      device: device,
      info: info
    } do
      # "e" and a combining acute accent: one grapheme, two characters.
      combining = String.duplicate("e\u0301", 200)
      assert String.length(combining) == 200

      :ok = Alarms.sync(info, %{combining => "400 characters", "Real" => "kept"})

      assert [%{alarm: "Real"}] = stored(device)
    end

    test "one device's alarms do not touch another's", %{org: org, product: product, firmware: firmware, info: info} do
      other = Fixtures.device_fixture(org, product, firmware)
      other_info = %DeviceInfo{device_id: other.id, product_id: product.id, org_id: org.id}

      :ok = Alarms.sync(info, %{"HighTemp" => "too hot"})
      :ok = Alarms.sync(other_info, %{"LowDisk" => "nearly full"})
      :ok = Alarms.sync(other_info, %{})

      assert [%{alarm: "HighTemp"}] = stored(%{id: info.device_id})
      assert stored(other) == []
    end
  end

  describe "sync_snapshot/3" do
    test "raises each alarm at its own time, and resolves what it leaves out", %{device: device, info: info} do
      :ok = Alarms.sync(info, %{"Stale" => nil})
      earlier = DateTime.add(DateTime.utc_now(), -1, :hour)

      :ok = Alarms.sync_snapshot(info, [{"HighTemp", "too hot", earlier}, {"LowDisk", nil, nil}], DateTime.utc_now())

      assert [%{alarm: "HighTemp", raised_at: ^earlier}, %{alarm: "LowDisk"}] = stored(device)
    end

    test "accepts times without fractional seconds", %{device: device, info: info} do
      at = DateTime.truncate(DateTime.utc_now(), :second)

      :ok = Alarms.sync_snapshot(info, [{"HighTemp", nil, at}], at)

      assert [%{raised_at: raised_at}] = stored(device)
      assert DateTime.compare(raised_at, at) == :eq
    end
  end

  describe "raise_alarm/4" do
    test "keeps 1,000 code points of a description, and none PostgreSQL can't store", context do
      %{device: device, info: info} = context

      :ok = Alarms.raise_alarm(info, "Combining", "e" <> String.duplicate("\u0301", 2_000))
      :ok = Alarms.raise_alarm(info, "Long", String.duplicate("é", 1_200))
      :ok = Alarms.raise_alarm(info, "Nul", "bad\0byte")
      :ok = Alarms.raise_alarm(info, "Term", {:disk, String.duplicate("x", 2_000)})
      :ok = Alarms.raise_alarm(info, "With\0Nul", "never stored")

      assert [combining, long, nul, term] = stored(device)
      assert combining.description |> String.codepoints() |> length() == 1_000
      assert %{alarm: "Long"} = long
      assert String.length(long.description) == 1_000
      assert %{alarm: "Nul", description: nil} = nul
      assert %{alarm: "Term"} = term
      assert String.length(term.description) <= 1_000
    end

    test "raises one alarm and leaves the others", %{device: device, info: info} do
      :ok = Alarms.sync(info, %{"LowDisk" => "nearly full"})
      :ok = Alarms.raise_alarm(info, "HighTemp", "too hot")

      assert [%{alarm: "HighTemp", description: "too hot"}, %{alarm: "LowDisk"}] = stored(device)
    end

    test "a repeat keeps raised_at and takes the new description", %{device: device, info: info} do
      earlier = DateTime.add(DateTime.utc_now(), -30, :minute)

      :ok = Alarms.raise_alarm(info, "HighTemp", "too hot", earlier)
      [%{raised_at: raised_at}] = stored(device)

      :ok = Alarms.raise_alarm(info, "HighTemp", "still too hot")

      assert [%{raised_at: ^raised_at, description: "still too hot"}] = stored(device)
    end

    test "strips the Elixir. prefix and coerces the description", %{device: device, info: info} do
      :ok = Alarms.raise_alarm(info, "Elixir.MyApp.HighTemp", %{"celsius" => 91})

      assert [%{alarm: "MyApp.HighTemp", description: description}] = stored(device)
      assert description =~ "celsius"
    end

    test "accepts a time without fractional seconds", %{device: device, info: info} do
      at = DateTime.truncate(DateTime.utc_now(), :second)

      :ok = Alarms.raise_alarm(info, "HighTemp", nil, at)

      assert [%{raised_at: raised_at}] = stored(device)
      assert DateTime.compare(raised_at, at) == :eq
    end

    test "ignores a name that cannot be stored", %{device: device, info: info} do
      :ok = Alarms.raise_alarm(info, "Elixir.", "empty once stripped")
      :ok = Alarms.raise_alarm(info, String.duplicate("a", 256), "too long for the column")

      assert stored(device) == []
    end
  end

  describe "clear_alarm/3" do
    test "clears one alarm and leaves the others", %{device: device, info: info} do
      :ok = Alarms.sync(info, %{"HighTemp" => "too hot", "LowDisk" => "nearly full"})
      :ok = Alarms.clear_alarm(info, "Elixir.HighTemp")

      assert [%{alarm: "LowDisk"}] = stored(device)
    end

    test "clearing an alarm that is not raised does nothing", %{device: device, info: info} do
      :ok = Alarms.sync(info, %{"LowDisk" => "nearly full"})
      :ok = Alarms.clear_alarm(info, "HighTemp")

      assert [%{alarm: "LowDisk"}] = stored(device)
    end
  end

  describe "reads" do
    test "current_alarms_for_device/1 returns nil when there are none", %{device: device} do
      assert Alarms.current_alarms_for_device(device) == nil
    end

    test "current_alarms_for_device/1 returns name, description and when it was raised", %{
      device: device,
      info: info
    } do
      :ok = Alarms.sync(info, %{"HighTemp" => "too hot"})
      [%{raised_at: raised_at}] = stored(device)

      assert Alarms.current_alarms_for_device(device) == [{"HighTemp", "too hot", raised_at}]
    end

    test "get_current_alarm_types/1 is the product's distinct raised alarms", %{
      org: org,
      product: product,
      firmware: firmware,
      info: info
    } do
      other = Fixtures.device_fixture(org, product, firmware)
      other_info = %DeviceInfo{device_id: other.id, product_id: product.id, org_id: org.id}

      :ok = Alarms.sync(info, %{"HighTemp" => "too hot", "LowDisk" => "nearly full"})
      :ok = Alarms.sync(other_info, %{"HighTemp" => "too hot"})

      assert Alarms.get_current_alarm_types(product.id) == ["HighTemp", "LowDisk"]
    end

    test "current_alarms_count/1 counts devices, not alarms", %{
      org: org,
      product: product,
      firmware: firmware,
      info: info
    } do
      other = Fixtures.device_fixture(org, product, firmware)
      other_info = %DeviceInfo{device_id: other.id, product_id: product.id, org_id: org.id}

      :ok = Alarms.sync(info, %{"HighTemp" => "too hot", "LowDisk" => "nearly full"})
      :ok = Alarms.sync(other_info, %{"HighTemp" => "too hot"})

      assert Alarms.current_alarms_count(product.id) == 2

      :ok = Alarms.sync(other_info, %{})

      assert Alarms.current_alarms_count(product.id) == 1
    end
  end
end

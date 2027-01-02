defmodule NervesHub.ProductNotifications.CopyTest do
  use ExUnit.Case, async: true

  alias NervesHub.ProductNotifications.Copy
  alias NervesHub.Products.Notification

  # As a notification reads back from the database, with string keys.
  defp notification(kind, metadata, stored \\ %{}) do
    %Notification{
      kind: kind,
      metadata: Map.new(metadata, fn {key, value} -> {to_string(key), value} end),
      title: stored[:title],
      message: stored[:message]
    }
  end

  describe "card/1 and full/2" do
    test "the card leaves out what the notification is about, and the full copy names it" do
      metadata = %{identifier: "sp-0042", host: "devices.example.com"}

      card = Copy.card(notification(:wrong_websocket_host, metadata))
      full = Copy.full(:wrong_websocket_host, metadata)

      assert card.title == "A device connected to the wrong host."
      assert full.title == card.title
      assert card.message =~ "It connected to the management host instead of devices.example.com"
      refute card.message =~ "sp-0042"
      assert full.message =~ "The device 'sp-0042' connected to the management host"
    end

    test "an integration's card leaves out where it was posting" do
      metadata = %{channel: "fleet-alerts", reason: "the bot was removed from the channel"}

      assert Copy.card(notification(:slack_subscription_disabled, metadata)).message =~
               "stopped posting because the bot was removed from the channel."

      assert Copy.full(:slack_subscription_disabled, metadata).message =~
               "stopped posting to #fleet-alerts because the bot was removed from the channel."
    end

    test "a workflow says whether it failed or is waiting" do
      waiting = %{deployment_group: "Canary", step_number: 2, step: "Approval", reason: "awaiting_approval"}
      failed = %{waiting | reason: "failed"} |> Map.put(:failed_count, 3)

      assert Copy.card(notification(:workflow_halted, waiting)).title ==
               "A deployment workflow is waiting for approval."

      assert %{title: "A deployment workflow stopped after devices failed to update.", message: message} =
               Copy.card(notification(:workflow_halted, failed))

      assert message =~ "Step 2 ('Approval') failed: 3 devices could not take the update."
      refute message =~ "Canary"
      assert Copy.full(:workflow_halted, failed).message =~ "of the workflow for deployment group 'Canary'"
    end

    test "a monitor step says the devices it watches got worse" do
      metadata = %{
        deployment_group: "Canary",
        step_number: 2,
        step: "Watch canaries",
        reason: "got_worse",
        failed_count: 1
      }

      assert %{title: "A deployment workflow stopped after updated devices got worse.", message: message} =
               Copy.card(notification(:workflow_halted, metadata))

      assert message =~ "1 device it watches got worse after updating."
      assert message =~ "until somebody watches again or skips the step."
    end

    test "a wrong clock says which way and how far, and blames a slow connection only for a little" do
      clock = fn offset ->
        Copy.card(notification(:wrong_device_clock, %{identifier: "sp-0042", clock_offset_seconds: offset})).message
      end

      assert clock.(-420) =~
               "It signs each connection request with the time, and its clock is about 7 minutes behind, so"

      assert clock.(-420) =~ "NTP uses UDP port 123, which firewalls often block."
      assert clock.(4 * 3600) =~ "its clock is about 4 hours ahead"
      assert clock.(-3 * 86_400) =~ "its clock is about 3 days behind"
      assert clock.(-1_798_848_000) =~ "its clock is about 57 years behind"

      assert clock.(-100) =~ "they're about 2 minutes old when they reach"
      assert clock.(-100) =~ "Its clock is running behind, or its connection is very slow."

      assert Copy.full(:wrong_device_clock, %{identifier: "sp-0042", clock_offset_seconds: -420}).message =~
               "The device 'sp-0042' signs each connection request"
    end

    test "a wrong secret names the device only when the key is the device's own" do
      assert Copy.card(notification(:wrong_shared_secret, %{key: "nhp_abcdefgh…"})).message =~
               "A device uses the product's shared secret key nhp_abcdefgh…, but signs"

      assert Copy.full(:wrong_shared_secret, %{key: "nhd_abcdefgh…", identifier: "sp-0042"}).message =~
               "The device 'sp-0042' uses the shared secret key nhd_abcdefgh…, but signs"
    end

    test "a deactivated secret used for devices the product doesn't have may have leaked" do
      card = Copy.card(notification(:deactivated_secret_unregistered_device, %{key: "nhp_abcdefgh…"}))

      assert card.title == "A deactivated shared secret is used for devices that aren't registered."

      assert card.message =~
               "the shared secret nhp_abcdefgh…, which has been deactivated, as devices this product doesn't have"

      assert card.message =~ "the secret may have leaked"

      # A device's own key says whose it is, as it can't be told from its start.
      owned = %{key: "nhd_abcdefgh…", key_identifier: "sp-0042"}

      assert Copy.card(notification(:deactivated_secret_unregistered_device, owned)).message =~
               "the shared secret nhd_abcdefgh… of the device 'sp-0042', which has been deactivated"
    end

    test "a device import says how it went" do
      assert Copy.card(notification(:device_bulk_create, %{created: 240, failed: 3})).message ==
               "240 devices were added, and 3 could not be. Check the manifest for the ones that failed."

      assert Copy.card(notification(:device_bulk_create, %{created: 1, failed: 0})).message ==
               "1 device was added, along with its certificate."

      assert Copy.card(notification(:device_bulk_create, %{created: 0, failed: 1})).message ==
               "The only device in the manifest could not be added. Check that the manifest is valid."

      assert Copy.card(notification(:device_bulk_create, %{created: 0, failed: 4})).message ==
               "None of the 4 devices in the manifest could be added. Check that the manifest is valid."
    end

    test "falls back to what was stored for a notification its copy can't be written for" do
      stored = %{title: "An old title.", message: "An old message about 'sp-0042'."}

      # Raised before webhooks stored the reason they were turned off.
      assert Copy.card(notification(:webhook_disabled, %{webhook_id: 1, host: "example.com"}, stored)) == stored
      # Raised before kinds existed, with a key no kind matches.
      assert Copy.card(notification(nil, %{}, stored)) == stored
    end
  end

  test "a product at its limit of metric names reads the same on the card and away from it" do
    metadata = %{identifier: "sp-0042", example_key: "rx_0193", max_keys: 50}

    card = Copy.card(notification(:metric_keys_limit, metadata))

    assert card == Copy.full(:metric_keys_limit, metadata)
    assert card.title == "Devices reported more metric names than NervesHub keeps for a product."

    assert card.message =~
             "Devices in this product have reported 50 metric names besides the default ones in the last 30 days"

    assert card.message =~ "New names are dropped, such as 'rx_0193' from the device 'sp-0042'"
  end

  test "an oversized metric name stored before it was cut by bytes is shown cut by bytes" do
    # One grapheme: a letter and 1,000 combining accents, two bytes each.
    key = "a" <> String.duplicate("\u0301", 1000)
    metadata = %{identifier: "sp-0042", example_key: key, count: 1, max_bytes: 64}

    message = Copy.card(notification(:oversized_metric_keys, metadata)).message

    assert [_, shown] = Regex.run(~r/starting with '(.*?)'\./su, message)
    assert byte_size(shown) <= 64
    assert String.valid?(shown)
  end

  describe "rollup/4" do
    test "writes one card for a kind raised on many devices" do
      latest = notification(:wrong_websocket_host, %{identifier: "sp-0042", host: "devices.example.com"})

      assert Copy.rollup(:wrong_websocket_host, 38, 38, latest) == %{
               title: "38 devices connected to the wrong host.",
               message: "They connected to the management host instead of devices.example.com, and were redirected."
             }
    end

    test "writes counts with thousands separators" do
      latest = notification(:duplicate_device_identifier, %{identifier: "sp-0042"})

      assert %{title: "1,204 devices tried to connect with identifiers already in use."} =
               Copy.rollup(:duplicate_device_identifier, 1_204, 1_204, latest)
    end

    test "a card of one notification is that notification's card" do
      latest = notification(:missing_firmware_metadata, %{identifier: "sp-0042"})

      assert Copy.rollup(:missing_firmware_metadata, 1, 1, latest) == Copy.card(latest)
    end

    test "a card of one device's extension failures names none of them" do
      latest = notification(:extension_failure, %{identifier: "sp-0042", extension: "geo", reason: ":enoent"})

      assert %{title: "A device had 2 extension failures.", message: message} =
               Copy.rollup(:extension_failure, 1, 2, latest)

      refute message =~ "geo"
    end
  end

  describe "alarm_names_limit" do
    test "names the device and the first alarm it didn't keep, and says what to do" do
      metadata = %{identifier: "probe-7", alarm: "Sensor.42.Timeout", max_names: 10}

      card = Copy.card(notification(:alarm_names_limit, metadata))
      full = Copy.full(:alarm_names_limit, metadata)

      assert card.title == "A device raised more different alarms than NervesHub keeps."
      assert card.message =~ "It raised more than 10 different alarms in a day"
      assert card.message =~ "'Sensor.42.Timeout'"
      assert card.message =~ "move that into the alarm's description"
      assert full.message =~ "The device 'probe-7' raised more than 10 different alarms"
      assert Copy.detail(notification(:alarm_names_limit, metadata)) == "Sensor.42.Timeout"
    end

    test "rolls many devices up into one card" do
      latest = notification(:alarm_names_limit, %{identifier: "a", alarm: "X", max_names: 10})

      assert %{title: "3 devices raised more different alarms than NervesHub keeps.", message: message} =
               Copy.rollup(:alarm_names_limit, 3, 3, latest)

      assert message =~ "Past 10 different alarms in a day"
    end
  end

  test "detail/1 says what sets one device's notification apart" do
    assert Copy.detail(notification(:extension_failure, %{identifier: "a", extension: "geo", reason: ":enoent"})) ==
             "geo: :enoent"

    assert Copy.detail(notification(:too_many_metrics, %{identifier: "a", reported: 212, max_keys: 50})) ==
             "212 metrics"

    assert Copy.detail(notification(:wrong_websocket_host, %{identifier: "a", host: "b"})) == nil

    assert Copy.detail(notification(:invalid_device_metadata, %{identifier: "a", reasons: ["too_many"], count: 8})) ==
             "8 keys dropped"

    assert Copy.detail(notification(:invalid_device_metadata, %{identifier: "a", reasons: ["not_an_object"], count: 0})) ==
             "not an object"
  end

  describe "invalid_device_metadata" do
    test "says why keys were dropped, and names one" do
      metadata = %{identifier: "sp-0042", reasons: ["reserved", "too_many"], count: 9, example_key: "location"}

      assert Copy.card(notification(:invalid_device_metadata, metadata)).message ==
               "It sent metadata with names NervesHub sets itself and more than 32 keys. " <>
                 "9 keys were dropped, such as 'location', and the rest was kept."

      assert Copy.full(:invalid_device_metadata, metadata).message =~ "The device 'sp-0042' sent metadata"
    end

    test "says when a key had no name, without naming one" do
      metadata = %{identifier: "sp-0042", reasons: ["unnamed"], count: 1, example_key: nil}

      assert Copy.card(notification(:invalid_device_metadata, metadata)).message ==
               "It sent metadata with a key with no name. 1 key was dropped, and the rest was kept."
    end

    test "says when a key or value couldn't be stored as text" do
      metadata = %{identifier: "sp-0042", reasons: ["not_text"], count: 1, example_key: "notes"}

      assert Copy.card(notification(:invalid_device_metadata, metadata)).message ==
               "It sent metadata with text it can't store, such as a NUL character. " <>
                 "1 key was dropped, such as 'notes', and the rest was kept."
    end

    test "says when the connection had no room left for the report" do
      metadata = %{identifier: "sp-0042", reasons: ["full"], count: 2, example_key: "extra"}

      assert Copy.card(notification(:invalid_device_metadata, metadata)).message ==
               "It sent metadata with more than its connection holds (at most 32 of its keys and 16 KiB). " <>
                 "2 keys were dropped, such as 'extra', and none of that report was stored."
    end

    test "says when none of it could be stored" do
      metadata = %{identifier: "sp-0042", reasons: ["not_an_object"], count: 0, example_key: nil}

      assert Copy.card(notification(:invalid_device_metadata, metadata)).message ==
               "It sent metadata that wasn't an object of names and values, so none of it was stored. " <>
                 "Check the metadata its firmware reports."
    end

    test "rolls many devices up into one card" do
      latest = notification(:invalid_device_metadata, %{identifier: "a", reasons: ["too_long"], count: 1})

      assert %{title: "12 devices reported metadata NervesHub couldn't store."} =
               Copy.rollup(:invalid_device_metadata, 12, 12, latest)
    end
  end
end

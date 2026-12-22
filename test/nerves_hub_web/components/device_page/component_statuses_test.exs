defmodule NervesHubWeb.Components.DevicePage.ComponentStatusesTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ComponentUpdates.ComponentStatus
  alias NervesHub.Devices.DeviceComponent
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Support.Utils
  alias NervesHubWeb.Components.DevicePage.ComponentStatuses

  # A day that's never today, so times always carry their date.
  @at ~U[2026-12-01 10:00:00.000000Z]

  defp lock(attrs \\ []) do
    struct!(
      %DeviceComponent{
        id: 1,
        namespace: "zwave",
        vendor: "0129",
        model: "yrd256",
        model_name: "Assure YRD256",
        serial: "17441",
        name: "Office lock",
        versions: %{"firmware" => "2.5.9", "keypad_config" => "7"},
        missing_since: nil
      },
      attrs
    )
  end

  defp missing_lock(attrs), do: lock([reachable: false, missing_since: @at] ++ attrs)

  @firmware %ComponentArtifact{key: "firmware", version: "2.6.1", format: :binary}
  @keypad %ComponentArtifact{key: "keypad_config", version: "8", format: :binary}

  # An update as `ComponentUpdates.for_device/1` gives it.
  defp update(state, status \\ [], artifact \\ @firmware) do
    %{
      state: state,
      status: struct!(%ComponentStatus{updated_at: @at, status_since: @at}, status),
      artifact: artifact,
      deployment_group: "Production Fleet",
      release: "2.4.0"
    }
  end

  defp row(component, updates) do
    [row] = ComponentStatuses.rows([component], if(updates == [], do: %{}, else: %{component.id => updates}))
    row
  end

  defp text(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> squish()

  defp squish(text), do: text |> String.split() |> Enum.join(" ")

  defp note(row, away \\ nil) do
    (&ComponentStatuses.note/1) |> render_component(row: row, away: away, time_zone: "Etc/UTC") |> text()
  end

  describe "a component's status" do
    test "is working or missing without an update" do
      assert %{status: :working, update: nil, updates: []} = row(lock(), [])
      assert %{status: :missing, update: nil, updates: []} = row(missing_lock([]), [])
    end

    test "is how its update is going" do
      for state <- ComponentStatus.statuses() do
        update = update(state)
        assert %{status: ^state, update: ^update} = row(lock(), [update])
      end
    end

    test "is missing whatever its update says, which it keeps for the panel" do
      update = update(:failed, reason: :rejected)

      assert %{status: :missing, update: nil, updates: [^update]} = row(missing_lock([]), [update])
    end

    test "is working when nothing can confirm its update" do
      update = update(:unconfirmed)

      assert %{status: :working, update: ^update} = row(lock(), [update])
    end

    test "goes by the update that most needs saying, which is given first" do
      failed = update(:failed, [reason: :rejected], @keypad)

      assert %{status: :failed, update: ^failed, updates: [_, _]} = row(lock(), [failed, update(:downloading)])
    end

    test "needs attention when missing or failed, and is updating while an update goes on" do
      attention = [row(missing_lock([]), []), row(lock(), [update(:failed)])]
      idle = [row(lock(), []), row(lock(), [update(:unconfirmed)])]
      updating = for state <- ComponentStatus.statuses(), state != :failed, do: row(lock(), [update(state)])

      assert Enum.all?(attention, &ComponentStatuses.attention?/1)
      refute Enum.any?(attention, &ComponentStatuses.updating?/1)

      assert Enum.all?(updating, &ComponentStatuses.updating?/1)
      refute Enum.any?(updating, &ComponentStatuses.attention?/1)

      refute Enum.any?(idle, &(ComponentStatuses.attention?(&1) or ComponentStatuses.updating?(&1)))
    end
  end

  describe "away/2" do
    @asleep %DeviceConnection{
      status: :disconnected,
      disconnected_reason: :deep_sleep,
      disconnected_at: @at,
      expected_wake_at: DateTime.add(@at, 1, :hour)
    }

    test "is nothing while the device is connected" do
      assert ComponentStatuses.away(%DeviceConnection{status: :connected}, @at) == nil
      assert ComponentStatuses.away_note(nil) == nil
    end

    test "is asleep until the device is late to wake, and offline otherwise" do
      assert ComponentStatuses.away(@asleep, DateTime.add(@at, 30, :minute)) == :asleep
      assert ComponentStatuses.away(@asleep, DateTime.add(@at, 2, :day)) == :offline
      assert ComponentStatuses.away(%DeviceConnection{status: :disconnected}, @at) == :offline
      assert ComponentStatuses.away(nil, @at) == :offline

      assert ComponentStatuses.away_note(:asleep) == "The device is asleep. This is what it last reported."
      assert ComponentStatuses.away_note(:offline) == "The device is offline. This is what it last reported."
    end
  end

  describe "pill/1" do
    defp pill(status, away \\ nil), do: render_component(&ComponentStatuses.pill/1, status: status, away: away)

    test "names every status" do
      labels = %{
        working: "Working",
        missing: "Missing",
        queued: "Queued",
        waiting: "Waiting",
        downloading: "Downloading",
        installing: "Installing",
        installed: "Installed",
        retrying: "Retrying",
        failed: "Update failed"
      }

      for status <- [:working, :missing | ComponentStatus.statuses()] do
        assert text(pill(status)) == labels[status]
      end
    end

    test "is grey while the device is away, except for what failed" do
      assert pill(:downloading) =~ "bg-notice-soft"
      refute pill(:downloading, :offline) =~ "bg-notice-soft"
      refute pill(:working, :asleep) =~ "bg-success-soft"

      assert pill(:failed, :offline) =~ "bg-alert-soft"
    end
  end

  test "time/2 leaves the date out of a time today" do
    now = DateTime.utc_now()
    # Where it's midday, now is today whenever the test runs.
    time_zone = Utils.midday_time_zone()
    local_time = now |> DateTime.shift_zone!(time_zone) |> Calendar.strftime("%-I:%M %p")

    assert ComponentStatuses.time(now, time_zone) == local_time
    assert ComponentStatuses.time(@at, "Etc/UTC") == "Dec 1, 10:00 AM"
    assert ComponentStatuses.time(@at, "Asia/Tokyo") == "Dec 1, 7:00 PM"
    assert ComponentStatuses.time(nil, "Etc/UTC") == "an unknown time"
  end

  describe "note/1" do
    test "says since when a component is missing" do
      assert note(row(missing_lock([]), [])) == "Can't reach it since Dec 1, 10:00 AM"
      assert note(row(missing_lock(listed: false), [])) == "Stopped listing it at Dec 1, 10:00 AM"
    end

    test "says nothing where the pill and the version say it all" do
      assert note(row(lock(), [])) == ""
      for state <- [:queued, :downloading, :installing], do: assert(note(row(lock(), [update(state)])) == "")
    end

    test "says what a waiting one waits for, in the device's words where it gave any" do
      assert note(row(lock(), [update(:waiting)])) == "Starts once the device can reach it"

      assert note(row(lock(), [update(:waiting, detail: "Asleep, starts when it next wakes")])) ==
               "Asleep, starts when it next wakes"
    end

    test "says an installed one is being checked, or will be once the device is back" do
      row = row(lock(), [update(:installed)])

      assert note(row) == "Checking that it runs 2.6.1"
      assert note(row, :offline) == "Done once the component reports 2.6.1"
    end

    test "says why a try failed, and that there's another to come while the device is there" do
      row = row(lock(), [update(:retrying, reason: :download_failed, attempt: 2)])

      assert note(row) == "Couldn't download it on attempt 2, trying again"
      assert note(row, :offline) == "Couldn't download it on attempt 2"
      assert note(row(lock(), [update(:retrying, reason: :interrupted)])) == "Interrupted, trying again"
    end

    test "says why the device gave up, or what the component reported instead" do
      assert note(row(lock(), [update(:failed, reason: :rolled_back, detail: "health check failed after 90 s")])) ==
               "Rolled back: health check failed after 90 s"

      assert note(row(lock(), [update(:failed, reported_version: "2.5.9")])) == "Installed, then still reported 2.5.9"
    end

    test "says an update nothing can check was sent" do
      assert note(row(lock(), [update(:unconfirmed)])) == "Sent 2.6.1, can't confirm it"
    end

    test "names the key of an update to anything but the version the component goes by" do
      keypad = fn state, status -> note(row(lock(), [update(state, status, @keypad)])) end

      assert keypad.(:downloading, []) == "keypad_config 7 → 8"
      assert keypad.(:waiting, []) == "keypad_config 8 · Starts once the device can reach it"
      assert keypad.(:installed, []) == "Checking that it has keypad_config 8"
      assert keypad.(:failed, reason: :not_applicable) == "keypad_config 8 · Can't take this file"

      # Not reported yet, so there's nothing it's going from.
      assert note(row(lock(versions: %{}), [update(:queued, [], @keypad)])) == "keypad_config 8"
    end
  end

  describe "the version a component goes by" do
    defp versions(row), do: (&ComponentStatuses.versions/1) |> render_component(row: row) |> text()

    test "is what it's going from and to while an update to it goes on" do
      row = row(lock(), [update(:downloading)])

      assert ComponentStatuses.change(row) == {"2.5.9", "2.6.1"}
      assert versions(row) == "2.5.9 to 2.6.1"
    end

    test "is the one it reports otherwise" do
      for updates <- [[], [update(:failed)], [update(:unconfirmed)], [update(:downloading, [], @keypad)]] do
        row = row(lock(), updates)

        assert ComponentStatuses.change(row) == nil
        assert versions(row) == "2.5.9"
      end

      assert versions(row(missing_lock([]), [update(:downloading)])) == "2.5.9"
      assert versions(row(lock(versions: %{}), [])) == "—"
    end

    test "is left where it was by an update that failed, which is said beside it" do
      assert ComponentStatuses.not_installed(row(lock(), [update(:failed)])) == "2.6.1 not installed"

      assert ComponentStatuses.not_installed(row(lock(), [update(:downloading)])) == nil
      assert ComponentStatuses.not_installed(row(lock(), [update(:failed, [], @keypad)])) == nil
      assert ComponentStatuses.not_installed(row(missing_lock([]), [update(:failed)])) == nil
    end

    test "is a container's image, whichever of its digests the release fills" do
      digest = "sha256:9f2c6e1d" <> String.duplicate("0", 52) <> "4b07"
      image = %ComponentArtifact{key: "image_digest", version: digest, format: :image_reference, label: "2.6.1"}
      web = lock(namespace: "container", versions: %{"image" => "2.6.0", "image_digest" => "sha256:0000"})

      row = row(web, [update(:downloading, [], image)])
      assert ComponentStatuses.change(row) == {"2.6.0", "2.6.1"}
      assert ComponentStatuses.sends(row, "image") == {"2.4.0", "2.6.1"}
      assert ComponentStatuses.sends(row, "image_digest") == nil

      # With no name for it, its digest, cut short.
      assert ComponentStatuses.change(row(web, [update(:downloading, [], %{image | label: nil})])) ==
               {"2.6.0", "sha256:9f2c6e1d…4b07"}
    end

    test "is told apart from the component's other keys in what the release sends" do
      row = row(lock(), [update(:downloading), update(:queued, [], @keypad)])

      assert ComponentStatuses.sends(row, "firmware") == {"2.4.0", "2.6.1"}
      assert ComponentStatuses.sends(row, "keypad_config") == {"2.4.0", "8"}
      assert ComponentStatuses.sends(row, "power_profile") == nil
    end
  end

  describe "progress" do
    defp line(update), do: render_component(&ComponentStatuses.progress_line/1, update: update, class: "w-19")

    test "is drawn while a download or an install says how far it's got" do
      html = line(update(:downloading, progress: 38))
      assert text(html) == "38%"
      assert html =~ ~s(aria-valuenow="38")
      assert html =~ "width: 38%"

      assert text(line(update(:installing, progress: 0))) == "0%"
    end

    test "isn't drawn for anything else" do
      assert text(line(nil)) == ""
      assert text(line(update(:downloading))) == ""

      # What it had got to before it was told to try again.
      assert text(line(update(:retrying, progress: 38))) == ""
    end
  end

  describe "card_update/1" do
    defp card(row) do
      (&ComponentStatuses.card_update/1) |> render_component(row: row, away: nil, time_zone: "Etc/UTC") |> text()
    end

    test "gives a bar with when it began" do
      started = DateTime.add(DateTime.utc_now(), -5, :minute)

      assert card(row(lock(), [update(:downloading, progress: 38, started_at: started)])) ==
               "Started 5 minutes ago 38%"

      # A device that doesn't say how far it's got still says it's begun.
      assert card(row(lock(), [update(:installing, started_at: started)])) == "Started 5 minutes ago"
    end

    test "gives why one failed or is being tried again, and what that means" do
      started = DateTime.add(DateTime.utc_now(), -5, :minute)

      assert card(row(lock(), [update(:failed, reason: :rejected)])) ==
               "The component refused it 2.6.1 not installed"

      assert card(row(lock(), [update(:retrying, reason: :install_failed, attempt: 1, started_at: started)])) ==
               "Install failed on attempt 1, trying again Started 5 minutes ago"
    end

    test "says nothing of one that has only been queued" do
      assert card(row(lock(), [update(:queued)])) == ""
    end
  end

  describe "headline/1" do
    defp headline(row), do: (&ComponentStatuses.headline/1) |> render_component(row: row) |> text()

    test "says the status in words, with the version it's about" do
      assert headline(row(lock(), [])) == "Working"
      assert headline(row(lock(), [update(:queued)])) == "Queued to update"
      assert headline(row(lock(), [update(:waiting)])) == "Waiting to update"
      assert headline(row(lock(), [update(:downloading)])) == "Downloading 2.6.1"
      assert headline(row(lock(), [update(:retrying, [], @keypad)])) == "Retrying keypad_config 8"
      assert headline(row(lock(), [update(:failed)])) == "Update failed"
    end

    test "says how long a missing one has been gone" do
      since = DateTime.add(DateTime.utc_now(), -3, :hour)

      assert headline(row(missing_lock(missing_since: since), [])) == "Missing for 3 hours"
    end
  end

  describe "update_sections/1" do
    defp sections(row, assigns \\ []) do
      assigns = Keyword.merge([row: row, away: nil, time_zone: "Etc/UTC", retry_path: nil], assigns)
      doc = (&ComponentStatuses.update_sections/1) |> render_component(assigns) |> LazyHTML.from_fragment()

      %{
        failed: doc |> LazyHTML.query("#component-update-failed") |> LazyHTML.text() |> squish(),
        update: doc |> LazyHTML.query("#component-update") |> LazyHTML.text() |> squish(),
        retry: doc |> LazyHTML.query("#component-update-failed a") |> LazyHTML.attribute("href")
      }
    end

    test "nothing without an update" do
      assert sections(row(lock(), [])) == %{failed: "", update: "", retry: []}
    end

    test "says where an update has got, what sent it and what comes next" do
      started = DateTime.add(DateTime.utc_now(), -5, :minute)

      assert sections(row(lock(), [update(:downloading, progress: 38, started_at: started)])).update ==
               "Update Sent by release 2.4.0 of Production Fleet Updating to 2.6.1 Downloading · 38% " <>
                 "Started 5 minutes ago Then installs"

      assert sections(row(lock(), [update(:installing, started_at: started)])).update =~
               "Installing Started 5 minutes ago Then reports its version"

      assert sections(row(lock(), [update(:queued)])).update =~ "Starts when the updates ahead of it finish"
      assert sections(row(lock(), [update(:installed)])).update =~ "Done once the component reports 2.6.1"

      assert sections(row(lock(), [update(:waiting, status_since: started)])).update =~
               "Starts once the device can reach it Waiting for 5 minutes Then downloads and installs"

      assert sections(row(lock(), [update(:unconfirmed)])).update =~
               "Updated to 2.6.1 Can't confirm The device installed 2.6.1, but the component doesn't report a version to check"
    end

    test "gives the device's own words for a try that failed" do
      update = update(:retrying, reason: :download_failed, attempt: 2, detail: "the registry didn't answer")

      assert sections(row(lock(), [update])).update =~
               "Couldn't download it on attempt 2: the registry didn't answer The device decides when to try again"
    end

    test "leaves out when it began on a row that doesn't say" do
      update = update(:downloading, started_at: nil, status_since: nil)

      refute sections(row(lock(), [update])).update =~ "Started"
      refute sections(row(lock(), [%{update | state: :waiting}])).update =~ "Waiting for"
    end

    test "says why one failed, when, and that the device won't try it again" do
      failed = update(:failed, reason: :rolled_back, detail: "health check failed after 90 s", attempt: 1)

      assert sections(row(lock(), [failed])).failed ==
               "Why it needs attention Sent by release 2.4.0 of Production Fleet " <>
                 "The update to 2.6.1 failed, so it's still running 2.5.9. " <>
                 "Reason Rolled back Detail health check failed after 90 s Failed Dec 1, 10:00 AM, on attempt 1 " <>
                 "The device won't try 2.6.1 again by itself."

      # It says what it reported in place of a reason, and there's no detail to give.
      reported = update(:failed, reported_version: "2.5.9", detail: "ok")
      assert sections(row(lock(), [reported])).failed =~ "Reason Installed, then still reported 2.5.9 Failed Dec 1"
    end

    test "says what an update that failed leaves the component with" do
      sentence = fn component, artifact ->
        sections(row(component, [update(:failed, [reason: :rejected], artifact)])).failed
      end

      assert sentence.(lock(), @keypad) =~ "The update of keypad_config to 8 failed, so it still has 7."
      assert sentence.(lock(versions: %{}), @keypad) =~ "The update of keypad_config to 8 failed."
      assert sentence.(lock(versions: %{}), @firmware) =~ "The update to 2.6.1 failed."
    end

    test "links to where it's retried, for someone who can" do
      row = row(lock(), [update(:failed, reason: :rejected)])

      assert %{retry: [], failed: failed} = sections(row)
      refute failed =~ "Retry"

      assert %{retry: ["/components/lock#model-failures"], failed: failed} =
               sections(row, retry_path: "/components/lock#model-failures")

      assert failed =~ "Retry from the Assure YRD256 page"
    end

    test "gives a failed update and one still going a section each" do
      row = row(lock(), [update(:failed, [reason: :rejected], @keypad), update(:downloading)])

      assert %{failed: failed, update: update} = sections(row)
      assert failed =~ "The update of keypad_config to 8 failed"
      assert update =~ "Updating to 2.6.1"
    end

    test "doesn't claim to be why a missing component needs attention" do
      assert %{failed: "Update failed Sent by" <> _} =
               sections(row(missing_lock([]), [update(:failed, reason: :rejected)]))
    end

    test "says the device isn't there to get on with it" do
      row = row(lock(), [update(:downloading, progress: 38)])

      refute sections(row).update =~ "This is what it last reported."
      assert sections(row, away: :asleep).update =~ "The device is asleep. This is what it last reported."
    end
  end

  test "reported/1 says when the device last spoke, or nothing when it hasn't" do
    render = fn at ->
      render_component(&ComponentStatuses.reported/1,
        id: "reported",
        at: at,
        inner_block: %{__slot__: :inner_block, inner_block: fn _, _ -> "Reported" end}
      )
    end

    assert text(render.(DateTime.utc_now())) == "Reported just now"
    assert text(render.(DateTime.add(DateTime.utc_now(), -2, :minute))) == "Reported 2 minutes ago"
    assert render.(@at) =~ ~s(datetime="2026-12-01T10:00:00Z")
    assert text(render.(nil)) == ""
  end
end

defmodule NervesHubWeb.Components.DevicePage.ConnectionLaneTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias NervesHub.Devices.ConnectionTimeline
  alias NervesHubWeb.Components.DevicePage.ConnectionLane

  @from ~U[2026-11-17 00:00:00Z]
  @until ~U[2026-11-24 00:00:00Z]

  test "draws one tick per tenth of a percent however often a device reconnects" do
    # A reconnect every ten seconds for a week.
    reconnects = for seconds <- 10..(7 * 24 * 3600 - 10)//10, do: DateTime.add(@from, seconds)
    timeline = %ConnectionTimeline{offline: [], reconnects: reconnects}

    html =
      render_component(&ConnectionLane.lane/1,
        id: "lane",
        timeline: timeline,
        from: @from,
        until: @until,
        time_zone: "Etc/UTC"
      )

    ticks = html |> LazyHTML.from_fragment() |> LazyHTML.query("span.bg-reconnect-tick[style]") |> Enum.count()

    assert ticks <= 1001
    assert html =~ ">#{length(reconnects)}</span>"
  end

  test "draws offline spans too close together to tell apart as one" do
    # Online for a minute, then offline for a minute and a half, all week.
    offline =
      for start <- 60..(7 * 24 * 3600 - 300)//150 do
        %{
          from: DateTime.add(@from, start),
          until: DateTime.add(@from, start + 90),
          reason: "",
          interface: "wifi",
          ip_address: nil
        }
      end

    timeline = %ConnectionTimeline{offline: offline, reconnects: []}

    html =
      render_component(&ConnectionLane.lane/1,
        id: "lane",
        timeline: timeline,
        from: @from,
        until: @until,
        time_zone: "Etc/UTC"
      )

    spans = html |> LazyHTML.from_fragment() |> LazyHTML.query("button[data-lane-span]") |> Enum.count()

    assert spans == 1
    assert html =~ "Offline #{length(offline)} times"
    assert html =~ "Zoom in on the charts to see each one"
    assert html =~ ">#{length(offline)}</span>"
  end

  test "keeps offline spans apart when there's room between them" do
    offline = [
      %{
        from: DateTime.add(@from, 1, :hour),
        until: DateTime.add(@from, 2, :hour),
        reason: "Stale connection",
        interface: "wifi",
        ip_address: nil
      },
      %{
        from: DateTime.add(@from, 1, :day),
        until: DateTime.add(@from, 25, :hour),
        reason: "",
        interface: nil,
        ip_address: nil
      }
    ]

    html =
      render_component(&ConnectionLane.lane/1,
        id: "lane",
        timeline: %ConnectionTimeline{offline: offline},
        from: @from,
        until: @until,
        time_zone: "Etc/UTC"
      )

    assert html |> LazyHTML.from_fragment() |> LazyHTML.query("button[data-lane-span]") |> Enum.count() == 2
    assert html =~ "Stopped sending heartbeats"
    refute html =~ "times"
  end

  describe "refused connections" do
    # A day, with the device offline from 6:20 to 11:10 in the morning.
    @day ~U[2026-11-17 00:00:00Z]
    @day_end ~U[2026-11-18 00:00:00Z]

    defp on_the_day(time), do: DateTime.new!(~D[2026-11-17], time, "Etc/UTC")

    defp offline(from \\ ~T[06:20:00], until \\ ~T[11:10:00]) do
      %{
        from: on_the_day(from),
        until: until && on_the_day(until),
        reason: "Stale connection",
        interface: "ethernet",
        ip_address: "10.0.4.17"
      }
    end

    defp refused(from, until, count, attrs \\ %{}) do
      Map.merge(
        %{
          from: on_the_day(from),
          until: on_the_day(until),
          count: count,
          kind: :wrong_device_clock,
          key: "",
          key_identifier: "",
          clock_offset_seconds: -420
        },
        attrs
      )
    end

    defp wrong_secret(), do: %{kind: :wrong_shared_secret, clock_offset_seconds: nil}

    defp draw(attrs) do
      html =
        render_component(
          &ConnectionLane.lane/1,
          Map.merge(
            %{
              id: "lane",
              timeline: %ConnectionTimeline{offline: [offline()]},
              from: @day,
              until: @day_end,
              time_zone: "Etc/UTC"
            },
            attrs
          )
        )

      LazyHTML.from_fragment(html)
    end

    defp text(document, selector),
      do: document |> LazyHTML.query(selector) |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()

    defp count(document, selector), do: document |> LazyHTML.query(selector) |> Enum.count()

    test "fills in the time it was being refused while offline, and says why" do
      document = draw(%{refused: [refused(~T[08:55:00], ~T[11:08:00], 84)]})

      assert text(document, "p") == "Online 80% · 84 refused, clock 7 min behind · 1 disconnect · 0 reconnects"

      # From 8:55, 155 of the 290 minutes in, to when it got in at 11:10.
      assert [style] = document |> LazyHTML.query("[data-refused-fill]") |> LazyHTML.attribute("style")
      assert style == "left: 53.448%; width: 46.552%"

      assert text(document, "[role=tooltip]") ==
               "Nov 17, 6:20 AM – 11:10 AM Offline for 4 hr 50 min Stopped sending heartbeats " <>
                 "84 refused from 8:55 AM Clock 7 min behind Came back on Ethernet · 10.0.4.17"

      assert text(document, "[data-lane-detail]") =~ "84 refused from 8:55 AM Clock 7 min behind"

      assert document |> LazyHTML.query("button") |> LazyHTML.attribute("aria-label") == [
               "Offline for 4 hr 50 min, Nov 17, 6:20 AM – 11:10 AM, refused 84 times, clock 7 min behind"
             ]
    end

    test "only mentions one refused for under 10 minutes in the tooltip" do
      document = draw(%{refused: [refused(~T[11:09:00], ~T[11:09:00], 1)]})

      assert count(document, "[data-refused-fill]") == 0
      assert count(document, "[data-refused-summary]") == 0
      assert text(document, "[role=tooltip]") =~ "Refused once, clock 7 min behind Came back on Ethernet"
    end

    test "says nothing of one refused for under 10 minutes while it was online" do
      document = draw(%{refused: [refused(~T[14:00:00], ~T[14:05:00], 4)]})

      assert count(document, "button") == 1
      refute text(document, "#lane") =~ "efused"
    end

    test "marks where the reason changed" do
      refused = [
        refused(~T[08:00:00], ~T[09:58:00], 92, wrong_secret()),
        refused(~T[10:00:00], ~T[11:09:00], 1066, %{clock_offset_seconds: 50_400})
      ]

      document = draw(%{refused: refused})

      assert text(document, "p") =~ "1,158 refused for 2 reasons"
      assert count(document, "[data-refused-fill]") == 2
      assert count(document, "[data-refused-fill].border-l") == 1

      assert text(document, "[role=tooltip]") =~
               "92 refused from 8:00 AM Secret doesn't match its key 1,066 refused from 10:00 AM Clock 14 hr ahead"
    end

    test "draws a line along the bar for what was refused while it was online" do
      document = draw(%{refused: [refused(~T[14:40:00], ~T[15:45:00], 41, wrong_secret())]})

      assert text(document, "p") =~ "41 refused, secret doesn't match"
      assert count(document, "[data-refused-fill][class~='top-1/2']") == 1

      # Not an offline span, which the charts shade.
      assert count(document, "button") == 2
      assert count(document, "button[data-offline-from]") == 1

      assert text(document, "[data-lane-detail^=refused]") ==
               "41 connections refused 2:40 PM – 3:45 PM Secret doesn't match its key While this device was connected"
    end

    test "says since when for a device still being refused, up to now" do
      timeline = %ConnectionTimeline{offline: [offline(~T[06:20:00], nil)]}
      now = on_the_day(~T[12:20:00])
      refused = [refused(~T[09:20:00], ~T[12:19:00], 120)]
      document = draw(%{timeline: timeline, refused: refused, until: now, now: now})

      assert document |> LazyHTML.query("[data-refused-fill]") |> LazyHTML.attribute("style") == [
               "left: 50.0%; width: 50.0%"
             ]

      assert text(document, "[role=tooltip]") =~ "120 refused from 9:20 AM Clock 7 min behind Hasn't come back yet"
    end

    test "draws a device that has never connected on an empty track" do
      never = %{from: @day, until: nil, reason: nil, interface: nil, ip_address: nil}
      now = on_the_day(~T[16:00:00])

      document =
        draw(%{
          timeline: %ConnectionTimeline{offline: [never]},
          never_connected?: true,
          until: now,
          now: now,
          refused: [
            refused(~T[11:20:00], ~T[15:59:00], 196, %{
              kind: :deactivated_shared_secret,
              key: "nhp_8fKq2LxA…",
              clock_offset_seconds: nil
            })
          ]
        })

      assert text(document, "p") == "Never connected · 196 refused, secret deactivated"
      assert count(document, ".offline-hatch") == 0

      assert text(document, "[role=tooltip]") ==
               "Since Nov 17, 11:20 AM 196 connections refused Deactivated secret nhp_8fKq2LxA… Has never connected"

      assert text(document, "code") =~ "nhp_8fKq2LxA…"
    end

    test "counts only what was refused in the time shown" do
      refused = [refused(~T[08:00:00], ~T[09:00:00], 40), refused(~T[09:05:00], ~T[11:00:00], 60)]
      document = draw(%{refused: refused, from: on_the_day(~T[09:03:00]), until: on_the_day(~T[10:00:00])})

      assert text(document, "p") =~ "· 60 refused, clock 7 min behind"
      assert text(document, "[role=tooltip]") =~ "100 refused from 8:00 AM"
    end

    test "names the device another device's secret belongs to, and lists three reasons at most" do
      reused =
        for {owner, hour} <- Enum.with_index(["one", "two", "three", "four", ""], 6) do
          refused(Time.new!(hour, 30, 0), Time.new!(hour + 1, 29, 0), 30, %{
            kind: :device_key_reused,
            key_identifier: owner,
            clock_offset_seconds: nil
          })
        end

      document = draw(%{refused: reused})
      assert text(document, "[role=tooltip]") =~ "Secret belongs to one"
      assert text(document, "[role=tooltip]") =~ "Secret belongs to three and 2 more reasons"

      document = draw(%{refused: [List.last(reused)]})
      assert text(document, "[role=tooltip]") =~ "Secret belongs to another device"
      assert text(document, "p") =~ "30 refused, another device's secret"
    end

    test "doesn't blame the clock for a signature that may have been slow to arrive" do
      document = draw(%{refused: [refused(~T[08:00:00], ~T[09:00:00], 40, %{clock_offset_seconds: -130})]})
      assert text(document, "[role=tooltip]") =~ "Clock 2 min behind, or a slow connection"
    end

    test "counts attempts refused for a reason it doesn't know" do
      document = draw(%{refused: [refused(~T[08:00:00], ~T[09:00:00], 40, %{kind: nil})]})
      assert text(document, "p") =~ "· 40 refused · 1 disconnect"
    end
  end
end

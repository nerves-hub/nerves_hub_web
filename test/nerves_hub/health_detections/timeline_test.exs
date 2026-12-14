defmodule NervesHub.HealthDetections.TimelineTest do
  # Not async: statuses are read from the AnalyticsRepo (ClickHouse).
  use NervesHub.DataCase, async: false

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.HealthStatusSettings
  alias NervesHub.HealthDetections.Timeline

  @moduletag :tmp_dir

  @from ~U[2026-11-10 00:00:00Z]
  @until ~U[2026-11-17 00:00:00Z]

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware, %{tags: ["fleet"]})

    %{user: user, org: org, product: product, firmware: firmware, device: device}
  end

  defp at(day, hour), do: DateTime.new!(Date.new!(2026, 11, day), Time.new!(hour, 0, 0), "Etc/UTC")

  # With microseconds, as the history's DateTime64(6) column keeps them.
  defp row_at(day, hour), do: DateTime.new!(Date.new!(2026, 11, day), Time.new!(hour, 0, 0, {0, 6}), "Etc/UTC")

  describe "statuses/4" do
    test "begins with the status before the span and changes at each row", %{device: device} do
      Fixtures.health_history_fixture([
        {device, "warning", row_at(8, 12)},
        {device, "healthy", row_at(11, 6)},
        {device, "unhealthy", row_at(15, 6)},
        {device, "unhealthy", row_at(15, 9)},
        {device, "warning", row_at(16, 0)}
      ])

      assert {:ok, spans} = Timeline.statuses(device, nil, @from, @until)

      assert Enum.map(spans, &{&1.status, &1.from, &1.until}) == [
               {:warning, @from, row_at(11, 6)},
               {:healthy, row_at(11, 6), row_at(15, 6)},
               {:unhealthy, row_at(15, 6), row_at(16, 0)},
               {:warning, row_at(16, 0), @until}
             ]
    end

    test "knows nothing before a device's first row", %{device: device} do
      Fixtures.health_history_fixture([{device, "healthy", row_at(12, 0)}])

      assert {:ok, [%{status: :healthy, from: from, until: @until}]} = Timeline.statuses(device, nil, @from, @until)
      assert from == row_at(12, 0)
    end

    test "takes the device's status now when it has no row", %{device: device} do
      assert {:ok, [%{status: :warning, from: @from, until: @until}]} =
               Timeline.statuses(device, %{status: :warning, status_since: row_at(1, 0)}, @from, @until)

      assert {:ok, [%{status: :warning, from: from}]} =
               Timeline.statuses(device, %{status: :warning, status_since: row_at(14, 0)}, @from, @until)

      assert from == row_at(14, 0)
      assert {:ok, []} = Timeline.statuses(device, nil, @from, @until)
    end
  end

  describe "counted/3" do
    setup do
      %{counting: %HealthStatusSettings{}}
    end

    test "counts a threshold at each level it went through", %{counting: counting} do
      detection = %Detection{
        kind: :threshold,
        level: :warning,
        started_at: at(9, 14),
        ended_at: nil,
        metadata: %{
          "levels" => [
            [DateTime.to_unix(at(9, 14)), "warning"],
            [DateTime.to_unix(at(16, 6)), "unhealthy"],
            [DateTime.to_unix(at(16, 11)), "warning"]
          ]
        }
      }

      assert Timeline.counted(detection, counting, at(16, 16)) == [
               %{from: at(9, 14), until: at(16, 6), level: :warning},
               %{from: at(16, 6), until: at(16, 11), level: :unhealthy},
               %{from: at(16, 11), until: at(16, 16), level: :warning}
             ]
    end

    test "counts a threshold without its levels at the level it's at", %{counting: counting} do
      detection = %Detection{kind: :threshold, level: :unhealthy, started_at: at(9, 0), ended_at: at(9, 4)}

      assert Timeline.counted(detection, counting, at(16, 0)) == [
               %{from: at(9, 0), until: at(9, 4), level: :unhealthy}
             ]
    end

    test "counts a flapping connection from when it was confirmed until it ended", %{counting: counting} do
      detection = %Detection{
        kind: :flapping,
        stage: :confirmed,
        started_at: at(6, 8),
        confirmed_at: at(6, 9),
        ended_at: at(6, 16)
      }

      assert Timeline.counted(detection, counting, at(16, 0)) == [%{from: at(6, 9), until: at(6, 16), level: :warning}]
    end

    test "counts nothing for one never confirmed, or a kind that doesn't count", %{counting: counting} do
      suspected = %Detection{kind: :flapping, stage: :suspected, started_at: at(6, 8), ended_at: at(6, 9)}
      anomaly = %Detection{kind: :anomaly, stage: :confirmed, started_at: at(6, 8), confirmed_at: at(6, 9)}

      assert Timeline.counted(suspected, counting, at(16, 0)) == []
      assert Timeline.counted(anomaly, counting, at(16, 0)) == []
    end
  end

  describe "detections/4" do
    test "gives the open ones, then those that ended, newest first, of the kinds asked for", context do
      %{user: user, org: org, device: device} = context

      ended =
        Fixtures.flapping_detection_fixture(device, %{
          started_at: at(12, 0),
          ended_at: at(12, 6),
          end_reason: :recovered
        })

      open = Fixtures.flapping_detection_fixture(device, %{started_at: at(14, 0)})

      _before_span =
        Fixtures.flapping_detection_fixture(device, %{started_at: at(2, 0), ended_at: at(3, 0), end_reason: :recovered})

      _anomaly =
        Fixtures.flapping_detection_fixture(device, %{
          kind: :anomaly,
          key: "cpu_temp",
          detector: "basic",
          started_at: at(15, 0)
        })

      scope = scope(user, org)

      assert Enum.map(Timeline.detections(scope, device, [:flapping], {@from, @until}), & &1.id) == [open.id, ended.id]
      assert length(Timeline.detections(scope, device, [:flapping, :anomaly], {@from, @until})) == 3
    end

    test "gives nothing for a device the member doesn't see", context do
      %{org: org, product: product, firmware: firmware} = context
      hidden = Fixtures.device_fixture(org, product, firmware, %{tags: ["lab"]})
      _open = Fixtures.flapping_detection_fixture(hidden, %{started_at: at(14, 0)})

      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["fleet"]})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})

      assert Timeline.detections(scope(member, org, role), hidden, [:flapping], {@from, @until}) == []
    end
  end

  describe "fetch_open/4" do
    test "finds an open one of the kinds asked for, and nothing else", context do
      %{user: user, org: org, device: device} = context
      scope = scope(user, org)

      open = Fixtures.flapping_detection_fixture(device, %{started_at: at(14, 0)})

      ended =
        Fixtures.flapping_detection_fixture(device, %{
          started_at: at(12, 0),
          ended_at: at(12, 6),
          end_reason: :recovered
        })

      assert {:ok, %{id: id}} = Timeline.fetch_open(scope, device, [:flapping], open.id)
      assert id == open.id
      assert Timeline.fetch_open(scope, device, [:threshold], open.id) == {:error, :not_found}
      assert Timeline.fetch_open(scope, device, [:flapping], ended.id) == {:error, :not_found}
    end

    test "finds nothing on another device, or one the member doesn't see", context do
      %{user: user, org: org, product: product, firmware: firmware, device: device} = context
      hidden = Fixtures.device_fixture(org, product, firmware, %{tags: ["lab"]})
      open = Fixtures.flapping_detection_fixture(hidden, %{started_at: at(14, 0)})

      assert Timeline.fetch_open(scope(user, org), device, [:flapping], open.id) == {:error, :not_found}

      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["fleet"]})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})

      assert Timeline.fetch_open(scope(member, org, role), hidden, [:flapping], open.id) == {:error, :not_found}
    end
  end

  defp scope(user, org, role \\ :admin),
    do: user |> Repo.reload!() |> Scope.for_user() |> Scope.put_org(org) |> Scope.put_role(role)
end

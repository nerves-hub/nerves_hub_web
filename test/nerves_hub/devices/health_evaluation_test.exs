defmodule NervesHub.Devices.HealthEvaluationTest do
  # Not async: the disconnects tests read/write the AnalyticsRepo (ClickHouse).
  use NervesHub.DataCase, async: false

  alias NervesHub.Analytics.Buffer
  alias NervesHub.AnalyticsRepo
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Devices.DeviceConnectionHistory
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Devices.DeviceMetric
  alias NervesHub.Devices.HealthEvaluation
  alias NervesHub.Devices.Metrics
  alias NervesHub.Extensions.PubSub, as: ExtensionsPubSub
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.Products.HealthProfile
  alias NervesHub.Products.HealthProfileMetric
  alias NervesHub.Products.HealthProfiles
  alias Phoenix.Socket.Broadcast

  setup %{tmp_dir: tmp_dir} do
    AnalyticsRepo.query!("TRUNCATE TABLE device_metrics")
    on_exit(fn -> AnalyticsRepo.query!("TRUNCATE TABLE device_metrics") end)

    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)

    device_info = %{
      device_id: device.id,
      product_id: device.product_id,
      org_id: device.org_id,
      firmware_metadata: device.firmware_metadata
    }

    {:ok, %{user: user, org: org, product: product, firmware: firmware, device: device, device_info: device_info}}
  end

  # Readings land in ClickHouse the way production writes them: through
  # `Metrics.record/3`, flushed so the assertions don't race the buffer.
  defp insert_metric(device, key, value, minutes_ago \\ 0) do
    {:ok, %{^key => _}} =
      Metrics.record(device_info(device), %{key => value}, DateTime.add(DateTime.utc_now(), -minutes_ago, :minute))

    :ok = Buffer.flush(DeviceMetric)
  end

  defp device_info(device) do
    %DeviceInfo{
      device_id: device.id,
      device_identifier: device.identifier,
      org_id: device.org_id,
      product_id: device.product_id
    }
  end

  describe "against the default profile" do
    test "no samples means no opinion", %{device_info: device_info} do
      assert {:unknown, nil} = HealthEvaluation.evaluate(device_info, [])
    end

    test "samples under every threshold are healthy", %{device: device, device_info: device_info} do
      insert_metric(device, "cpu_usage_percent", 20.0)
      insert_metric(device, "mem_used_percent", 30.0)

      assert {:healthy, nil} = HealthEvaluation.evaluate(device_info, [])
    end

    test "a warning-level majority engages warning, with the window in the reason", %{
      device: device,
      device_info: device_info
    } do
      insert_metric(device, "cpu_usage_percent", 85.0)

      assert {:warning, reasons} = HealthEvaluation.evaluate(device_info, [])
      assert reasons.unhealthy == %{}

      assert reasons.warning == %{
               "cpu_usage_percent" => %{
                 value: 100,
                 threshold: 80.0,
                 operator: :gte,
                 period_seconds: 3600,
                 aggregation: :share
               }
             }
    end

    test "an alert-level majority beats a warning elsewhere", %{device: device, device_info: device_info} do
      insert_metric(device, "cpu_usage_percent", 85.0)
      insert_metric(device, "mem_used_percent", 95.0)

      assert {:unhealthy, reasons} = HealthEvaluation.evaluate(device_info, [])
      assert %{"mem_used_percent" => %{threshold: 80.0}} = reasons.unhealthy
      assert %{"cpu_usage_percent" => _} = reasons.warning
    end

    test "a single spike is one vote among many, not a trip", %{device: device, device_info: device_info} do
      insert_metric(device, "cpu_usage_percent", 100.0, 10)
      insert_metric(device, "cpu_usage_percent", 10.0, 5)
      insert_metric(device, "cpu_usage_percent", 10.0)

      assert {:healthy, nil} = HealthEvaluation.evaluate(device_info, [])
    end

    test "one absurd glitch reading doesn't poison the window", %{device: device, device_info: device_info} do
      # A cheap temperature sensor catching interference: a mean over this
      # window would sit in the thousands for as long as the reading stays
      # in it; one vote out of three engages nothing.
      insert_metric(device, "cpu_usage_percent", 30.0, 10)
      insert_metric(device, "cpu_usage_percent", 17_000.0, 5)
      insert_metric(device, "cpu_usage_percent", 31.0)

      assert {:healthy, nil} = HealthEvaluation.evaluate(device_info, [])
    end

    test "samples outside the measurement period are ignored", %{device: device, device_info: device_info} do
      insert_metric(device, "cpu_usage_percent", 100.0, 90)
      insert_metric(device, "cpu_usage_percent", 20.0)

      assert {:healthy, nil} = HealthEvaluation.evaluate(device_info, [])
    end

    test "readings still in the write buffer are judged in hand", %{device_info: device_info} do
      # Nothing stored, nothing flushed: the sample exists only in this call.
      in_hand = [{"cpu_usage_percent", DateTime.utc_now(), 95.0}]

      assert {:unhealthy, %{unhealthy: %{"cpu_usage_percent" => %{value: 100}}}} =
               HealthEvaluation.evaluate(device_info, in_hand)
    end

    test "readings already flushed are counted once, not again in hand", %{device: device, device_info: device_info} do
      insert_metric(device, "cpu_usage_percent", 20.0, 20)
      insert_metric(device, "cpu_usage_percent", 20.0, 10)

      # The report's reading has reached ClickHouse before its evaluation runs,
      # as it does once evaluation is queued behind a flush.
      now = DateTime.utc_now()
      {:ok, %{"cpu_usage_percent" => 95.0}} = Metrics.record(device_info(device), %{"cpu_usage_percent" => 95.0}, now)
      :ok = Buffer.flush(DeviceMetric)

      # One high reading of three is short of a majority. Counted twice, it
      # would be two of four, which engages.
      assert {:healthy, nil} = HealthEvaluation.evaluate(device_info, [{"cpu_usage_percent", now, 95.0}])
    end

    test "metrics outside the profile do not affect the status", %{device: device, device_info: device_info} do
      insert_metric(device, "my_custom_metric", 1_000_000.0)

      assert {:unknown, nil} = HealthEvaluation.evaluate(device_info, [])
    end
  end

  describe "a low-is-unhealthy metric" do
    test "a dropping frame rate engages", %{product: product, device: device, device_info: device_info} do
      {:ok, _} =
        product.id
        |> HealthProfiles.resolve(nil)
        |> HealthProfiles.add_metric(%{
          "key" => "fps",
          "operator" => "lte",
          "warning_threshold" => "25",
          "warning_period_seconds" => "3600",
          "alert_threshold" => "15",
          "alert_period_seconds" => "3600"
        })

      insert_metric(device, "fps", 12.0)

      assert {:unhealthy, reasons} = HealthEvaluation.evaluate(device_info, [])
      assert %{"fps" => %{threshold: 15.0, operator: :lte}} = reasons.unhealthy
    end
  end

  describe "profile resolution" do
    test "a platform profile overrides the default for its platform", %{
      product: product,
      device: device,
      device_info: device_info
    } do
      {:ok, profile} = HealthProfiles.create_platform_profile(product, device.firmware_metadata.platform)
      cpu = Enum.find(profile.metrics, &(&1.key == "cpu_usage_percent"))
      {:ok, _} = HealthProfiles.update_metric(cpu, %{"warning_threshold" => 10, "alert_threshold" => 15})

      insert_metric(device, "cpu_usage_percent", 20.0)

      assert {:unhealthy, reasons} = HealthEvaluation.evaluate(device_info, [])
      assert %{"cpu_usage_percent" => %{threshold: 15.0}} = reasons.unhealthy
    end

    test "without ClickHouse there is no history to window: legacy check on the report", %{
      device: device,
      device_info: device_info
    } do
      insert_metric(device, "cpu_usage_percent", 20.0)

      original = Application.get_env(:nerves_hub, :analytics_enabled)
      Application.put_env(:nerves_hub, :analytics_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :analytics_enabled, original) end)

      # The stored low readings are invisible; only the report is judged.
      assert {:unhealthy, reasons} =
               HealthEvaluation.evaluate(device_info, [{"cpu_usage_percent", DateTime.utc_now(), 95}])

      assert %{"cpu_usage_percent" => %{value: 95, threshold: 90}} = reasons.unhealthy
    end

    test "a product without any profile falls back to the legacy instantaneous check", %{device_info: device_info} do
      Repo.delete_all(HealthProfile)

      assert {:unhealthy, reasons} =
               HealthEvaluation.evaluate(device_info, [{"cpu_usage_percent", DateTime.utc_now(), 95}])

      assert %{"cpu_usage_percent" => %{value: 95, threshold: 90}} = reasons.unhealthy
    end
  end

  describe "Metrics.health_breach_counts/4" do
    # One query counts every metric in the profile, each row looking up its
    # own key's windows, thresholds and direction. Mixing them here is what
    # would catch a lookup that crossed keys.
    test "counts each key against its own windows, thresholds and direction", %{
      device: device,
      device_info: device_info
    } do
      insert_metric(device, "cpu_usage_percent", 85.0, 20)
      insert_metric(device, "cpu_usage_percent", 95.0, 3)
      insert_metric(device, "fps", 12.0, 20)
      insert_metric(device, "fps", 25.0, 3)
      insert_metric(device, "mem_used_percent", 50.0, 3)

      metrics = [
        %HealthProfileMetric{
          key: "cpu_usage_percent",
          operator: :gte,
          warning_threshold: 80.0,
          warning_period_seconds: 3600,
          alert_threshold: 90.0,
          alert_period_seconds: 600
        },
        %HealthProfileMetric{
          key: "fps",
          operator: :lte,
          warning_threshold: 30.0,
          warning_period_seconds: 600,
          alert_threshold: 15.0,
          alert_period_seconds: 3600
        },
        # No operator, as on rows from before the column: reads as :gte.
        %HealthProfileMetric{
          key: "mem_used_percent",
          operator: nil,
          warning_threshold: 40.0,
          warning_period_seconds: 600,
          alert_threshold: 60.0,
          alert_period_seconds: 600
        },
        %HealthProfileMetric{
          key: "no_readings",
          operator: :gte,
          warning_threshold: 1.0,
          warning_period_seconds: 600,
          alert_threshold: 2.0,
          alert_period_seconds: 600
        }
      ]

      now_minute = HealthEvaluation.minute(DateTime.utc_now())

      assert Metrics.health_breach_counts(device_info, metrics, now_minute) == %{
               "cpu_usage_percent" => %{warning: {2, 2}, alert: {1, 1}},
               "fps" => %{warning: {1, 1}, alert: {2, 1}},
               "mem_used_percent" => %{warning: {1, 1}, alert: {1, 0}},
               "no_readings" => %{warning: {0, 0}, alert: {0, 0}}
             }
    end
  end

  describe "evaluate_and_save/2" do
    test "an unchanged verdict still broadcasts, so an open page picks up the readings", %{
      device: device,
      device_info: device_info
    } do
      :ok = ExtensionsPubSub.subscribe_reports(device.id)

      reading = [{"cpu_usage_percent", DateTime.utc_now(), 20.0}]

      :ok = HealthEvaluation.evaluate_and_save(device_info, reading)
      assert_receive %Broadcast{event: "health_check_report"}, 500
      assert Repo.get_by(DeviceHealth, device_id: device.id).status == :healthy

      # Same verdict, so nothing is written — but new readings arrived, and
      # the charts and tiles on an open device page are drawn from those.
      before = Repo.get_by(DeviceHealth, device_id: device.id)

      :ok = HealthEvaluation.evaluate_and_save(device_info, reading)

      assert_receive %Broadcast{event: "health_check_report"}, 500
      assert Repo.get_by(DeviceHealth, device_id: device.id).updated_at == before.updated_at
    end
  end

  describe "threshold detections" do
    defp detections(device) do
      Detection
      |> where([f], f.device_id == ^device.id and f.kind == :threshold)
      |> order_by([f], f.id)
      |> Repo.all()
    end

    test "open with the verdict, move its level on the same row, and end when it's back under", %{
      device: device,
      device_info: device_info
    } do
      insert_metric(device, "cpu_usage_percent", 85.0, 3)
      :ok = HealthEvaluation.evaluate_and_save(device_info, [])

      assert [%Detection{key: "cpu_usage_percent", level: :warning, direction: :up, stage: :confirmed} = opened] =
               detections(device)

      assert %{"warning" => 80.0, "alert" => 90.0} = opened.metadata

      # The same verdict writes nothing.
      :ok = HealthEvaluation.evaluate_and_save(device_info, [])
      assert [%Detection{updated_at: updated_at}] = detections(device)
      assert updated_at == opened.updated_at

      insert_metric(device, "cpu_usage_percent", 95.0, 2)
      insert_metric(device, "cpu_usage_percent", 95.0, 1)
      :ok = HealthEvaluation.evaluate_and_save(device_info, [])

      assert [%Detection{id: id, level: :unhealthy} = moved] = detections(device)
      assert id == opened.id
      assert [{_engaged, :warning}, {_moved, :unhealthy}] = Detection.levels(moved)
      assert Repo.get_by(DeviceHealth, device_id: device.id).status == :unhealthy

      # Four readings under, in hand, outvote the three over.
      under = for seconds <- 1..4, do: {"cpu_usage_percent", DateTime.add(DateTime.utc_now(), -seconds), 20.0}
      :ok = HealthEvaluation.evaluate_and_save(device_info, under)

      assert [%Detection{id: ^id, end_reason: :recovered, ended_at: %DateTime{}, level: :unhealthy}] =
               detections(device)

      assert Repo.get_by(DeviceHealth, device_id: device.id).status == :healthy
    end

    test "end when the metric leaves the profile", %{product: product, device: device, device_info: device_info} do
      insert_metric(device, "cpu_usage_percent", 85.0)
      :ok = HealthEvaluation.evaluate_and_save(device_info, [])

      cpu =
        product.id |> HealthProfiles.resolve(nil) |> Map.fetch!(:metrics) |> Enum.find(&(&1.key == "cpu_usage_percent"))

      :ok = HealthProfiles.delete_metric(cpu)
      :ok = HealthEvaluation.evaluate_and_save(device_info, [])

      assert [%Detection{end_reason: :switched_off}] = detections(device)
    end

    test "are kept by the legacy check too", %{device: device, device_info: device_info} do
      original = Application.get_env(:nerves_hub, :analytics_enabled)
      Application.put_env(:nerves_hub, :analytics_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :analytics_enabled, original) end)

      :ok = HealthEvaluation.evaluate_and_save(device_info, [{"cpu_usage_percent", DateTime.utc_now(), 95}])

      assert [%Detection{key: "cpu_usage_percent", level: :unhealthy, metadata: %{"warning" => 80, "alert" => 90}}] =
               detections(device)

      :ok = HealthEvaluation.evaluate_and_save(device_info, [{"cpu_usage_percent", DateTime.utc_now(), 20}])

      assert [%Detection{end_reason: :recovered}] = detections(device)
    end
  end

  describe "the disconnects built-in" do
    setup %{product: product} do
      AnalyticsRepo.query!("TRUNCATE TABLE device_connection_history")
      on_exit(fn -> AnalyticsRepo.query!("TRUNCATE TABLE device_connection_history") end)

      profile = HealthProfiles.resolve(product.id, nil)

      {:ok, _} =
        HealthProfiles.add_metric(profile, %{
          "key" => "disconnects",
          "warning_threshold" => "3",
          "warning_period_seconds" => "3600",
          "alert_threshold" => "5",
          "alert_period_seconds" => "3600"
        })

      :ok
    end

    # Each row gets a distinct `established_at`: the ReplacingMergeTree dedupes
    # on (org_id, product_id, device_id, established_at).
    defp insert_disconnects(device, count, minutes_ago \\ 5) do
      base = DateTime.add(DateTime.utc_now(), -minutes_ago, :minute)

      for offset <- 1..count do
        connection = %DeviceConnection{
          id: Ecto.UUID.generate(version: 7),
          org_id: device.org_id,
          product_id: device.product_id,
          device_id: device.id,
          established_at: DateTime.add(base, -offset, :second),
          last_seen_at: base,
          disconnected_at: base
        }

        {:ok, _} =
          connection
          |> DeviceConnectionHistory.from_device_connection_changeset()
          |> AnalyticsRepo.insert()
      end

      :ok
    end

    test "enough disconnects in the window engage the levels", %{device: device, device_info: device_info} do
      insert_disconnects(device, 4)

      assert {:warning, reasons} = HealthEvaluation.evaluate(device_info, [])

      assert reasons.warning == %{
               "disconnects" => %{value: 4, threshold: 3.0, period_seconds: 3600, aggregation: :count}
             }

      insert_disconnects(device, 2, 10)

      assert {:unhealthy, reasons} = HealthEvaluation.evaluate(device_info, [])
      assert %{"disconnects" => %{value: 6}} = reasons.unhealthy
    end

    # It's to be removed, so it's left out of threshold detections.
    test "opens no threshold detection", %{device: device, device_info: device_info} do
      insert_disconnects(device, 6)

      :ok = HealthEvaluation.evaluate_and_save(device_info, [])

      assert Repo.get_by(DeviceHealth, device_id: device.id).status == :unhealthy
      assert Repo.all(from(f in Detection, where: f.device_id == ^device.id)) == []
    end

    test "disconnects outside the window are ignored", %{device: device, device_info: device_info} do
      insert_disconnects(device, 10, 90)

      # Zero disconnects in the window is a real observation, so the metric
      # counts as healthy rather than as having no opinion.
      assert {:healthy, nil} = HealthEvaluation.evaluate(device_info, [])
    end

    test "an unknown built-in key contributes no opinion", %{product: product, device_info: device_info} do
      profile = HealthProfiles.resolve(product.id, nil)

      # A row written by a newer release that knows more built-ins.
      %HealthProfileMetric{}
      |> HealthProfileMetric.changeset(%{
        health_profile_id: profile.id,
        key: "some_future_built_in",
        built_in: true,
        warning_threshold: 1.0,
        warning_period_seconds: 3600,
        alert_threshold: 2.0,
        alert_period_seconds: 3600
      })
      |> Repo.insert!()

      # The unknown built-in contributes nothing; the disconnects metric from
      # the setup still evaluates (zero disconnects -> healthy).
      assert {:healthy, nil} = HealthEvaluation.evaluate(device_info, [])
    end
  end
end

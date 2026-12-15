defmodule NervesHub.HealthSignalsTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts.Scope
  alias NervesHub.Anomalies
  alias NervesHub.Fixtures
  alias NervesHub.HealthSignals
  alias NervesHub.Products.Product

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org) |> Product.anomalies_changeset(:on) |> Repo.update!()
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

    [both, anomaly_only, older_anomaly, outlier_only] =
      for _ <- 1..4, do: Fixtures.device_fixture(org, product, firmware)

    scope = user |> Repo.reload!() |> Scope.for_user() |> Scope.put_org(org)

    %{
      scope: scope,
      product: product,
      firmware: firmware,
      both: both,
      anomaly_only: anomaly_only,
      older_anomaly: older_anomaly,
      outlier_only: outlier_only
    }
  end

  test "both signals first, then the anomaly open longest, then the outliers as found", context do
    %{scope: scope, product: product, firmware: firmware} = context
    now = DateTime.truncate(DateTime.utc_now(), :second)

    suspect(product, context.anomaly_only, DateTime.add(now, -1, :hour))
    suspect(product, context.older_anomaly, DateTime.add(now, -5, :hour))
    suspect(product, context.both, DateTime.add(now, -30, :minute))

    found = found(firmware, [context.outlier_only, context.both])

    assert %{total: 4, entries: entries} = HealthSignals.leading(scope, product, found, 10)

    assert Enum.map(entries, & &1.device.id) == [
             context.both.id,
             context.older_anomaly.id,
             context.anomaly_only.id,
             context.outlier_only.id
           ]

    [both | _] = entries
    assert [%{key: "mem_used_mb"}] = both.anomalies
    assert both.outlier.id == context.both.id
    assert both.firmware == firmware.version

    outlier_only = List.last(entries)
    assert outlier_only.anomalies == []
    assert outlier_only.firmware == firmware.version
    assert outlier_only.device.latest_connection == nil

    assert %{total: 4, entries: [_, _]} = HealthSignals.leading(scope, product, found, 2)
  end

  test "anomalies alone without outliers, and outliers alone where anomalies aren't visible", context do
    %{scope: scope, product: product, firmware: firmware} = context
    suspect(product, context.anomaly_only, DateTime.add(DateTime.utc_now(), -1, :hour))

    assert %{total: 1, entries: [%{outlier: nil}]} = HealthSignals.leading(scope, product, nil, 3)

    product = product |> Product.anomalies_changeset(:off) |> Repo.update!()
    found = found(firmware, [context.outlier_only])

    assert %{total: 1, entries: [%{anomalies: [], device: device}]} = HealthSignals.leading(scope, product, found, 3)
    assert device.id == context.outlier_only.id
  end

  defp suspect(product, device, started_at) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    {:ok, anomaly} =
      Anomalies.suspect(product.id, %{
        device_id: device.id,
        key: "mem_used_mb",
        detector: "basic",
        detector_version: "1",
        started_at: DateTime.truncate(started_at, :second),
        detected_at: now,
        usual_low: 1150.0,
        typical: 1180.0,
        usual_high: 1210.0,
        latest: 1288.0,
        latest_at: now,
        peak: 1302.0,
        last_outside_at: now,
        firmware_uuid: nil
      })

    anomaly
  end

  # What `Outliers.find/3` returns, for these devices on `firmware`.
  defp found(firmware, devices) do
    %{
      period: "24h",
      groups: [
        %{firmware_uuid: firmware.uuid, firmware: firmware, ram_mb: 2048, devices: 12, compared?: true}
      ],
      devices:
        for device <- devices do
          %{
            id: device.id,
            identifier: device.identifier,
            firmware_uuid: firmware.uuid,
            firmware: firmware,
            ram_mb: 2048,
            metrics: [
              %{key: "cpu_usage_percent", direction: :up, share: 1.0, hours: 8, value: 80.0, typical: 11.0, score: 9.0}
            ]
          }
        end
    }
  end
end

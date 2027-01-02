defmodule NervesHub.Devices.ConnectionRefusalsTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Devices.ConnectionRefusal
  alias NervesHub.Devices.ConnectionRefusals
  alias NervesHub.Fixtures
  alias NervesHub.ProductNotifications
  alias NervesHub.Products.Notification
  alias NervesHub.Workers.DeleteEndedConnectionRefusals
  alias Phoenix.Socket.Broadcast

  setup do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)

    %{user: user, org: org, product: product, now: DateTime.utc_now(:second)}
  end

  defp refusal(product, identifier, offset \\ -420) do
    %{
      product_id: product.id,
      kind: :wrong_device_clock,
      subject: identifier,
      identifier: identifier,
      metadata: %{identifier: identifier, clock_offset_seconds: offset}
    }
  end

  defp minutes_ago(now, minutes), do: DateTime.add(now, -minutes, :minute)

  # Refused long enough ago, and for long enough, to have been notified.
  defp notified!(product, identifier, now) do
    :waiting = ConnectionRefusals.record(refusal(product, identifier), minutes_ago(now, 10))
    :notified = ConnectionRefusals.record(refusal(product, identifier), now)
  end

  describe "record/2" do
    test "notifies once a device has been refused for 10 minutes, and not before", %{product: product, now: now} do
      assert :waiting = ConnectionRefusals.record(refusal(product, "sp-1"), minutes_ago(now, 10))
      assert :waiting = ConnectionRefusals.record(refusal(product, "sp-1"), DateTime.add(now, -1, :second))
      refute Repo.exists?(Notification)

      assert :notified = ConnectionRefusals.record(refusal(product, "sp-1"), now)

      assert %Notification{kind: :wrong_device_clock, level: :warning, occurrence_count: 1} =
               notification = Repo.one!(Notification)

      assert notification.product_id == product.id
      assert notification.message =~ "The device 'sp-1' signs each connection request with the time"
    end

    test "waits for each device on its own", %{product: product, now: now} do
      assert :waiting = ConnectionRefusals.record(refusal(product, "sp-1"), minutes_ago(now, 10))
      assert :waiting = ConnectionRefusals.record(refusal(product, "sp-2"), now)
    end

    test "counts up and brings the details up to date from then on", %{product: product, now: now} do
      :notified = notified!(product, "sp-1", now)

      assert :repeated = ConnectionRefusals.record(refusal(product, "sp-1", -3600 * 5), now)

      assert %{occurrence_count: 2, metadata: %{"clock_offset_seconds" => -18_000}, message: message} =
               Repo.one!(Notification)

      assert message =~ "about 5 hours behind"
    end

    test "leaves a notification somebody dismissed dismissed", %{product: product, now: now} do
      :notified = notified!(product, "sp-1", now)
      Repo.delete_all(Notification)

      assert :dismissed = ConnectionRefusals.record(refusal(product, "sp-1"), now)
      refute Repo.exists?(Notification)
    end

    test "starts again after a day without a refusal", %{product: product, now: now} do
      :notified = notified!(product, "sp-1", minutes_ago(now, 25 * 60))
      Repo.delete_all(Notification)

      assert :waiting = ConnectionRefusals.record(refusal(product, "sp-1"), minutes_ago(now, 10))
      assert :notified = ConnectionRefusals.record(refusal(product, "sp-1"), now)
    end

    test "tells the notifications page only when there's something to show", %{product: product, now: now} do
      ProductNotifications.subscribe(product.id)

      :waiting = ConnectionRefusals.record(refusal(product, "sp-1"), minutes_ago(now, 10))
      refute_receive %Broadcast{}, 50

      :notified = ConnectionRefusals.record(refusal(product, "sp-1"), now)
      assert_receive %Broadcast{event: "created"}
    end
  end

  describe "report/1" do
    test "records at most one refusal a minute for each device", %{product: product} do
      assert :ok = ConnectionRefusals.report(refusal(product, "sp-1"))
      Repo.update_all(ConnectionRefusal, set: [last_refused_at: ~U[2026-01-01 00:00:00Z]])

      assert :ok = ConnectionRefusals.report(refusal(product, "sp-1"))
      assert :ok = ConnectionRefusals.report(refusal(product, "sp-2"))

      assert %{last_refused_at: ~U[2026-01-01 00:00:00Z]} = Repo.get_by!(ConnectionRefusal, subject: "sp-1")
      assert Repo.get_by!(ConnectionRefusal, subject: "sp-2")
    end

    test "leaves out a name that can't be stored", %{product: product} do
      for name <- ["bad\0name", <<0xFF>>, "", String.duplicate("a", 201)] do
        assert :ok = ConnectionRefusals.report(refusal(product, name))
        assert :ok = ConnectionRefusals.report(%{refusal(product, "owner") | identifier: name})
      end

      refute Repo.exists?(ConnectionRefusal)
    end
  end

  describe "clear/2" do
    test "forgets the device's refusals and takes back its notifications, in that product alone", %{
      user: user,
      org: org,
      product: product,
      now: now
    } do
      other_product = Fixtures.product_fixture(user, org)
      :notified = notified!(product, "sp-1", now)
      :notified = notified!(product, "sp-2", now)
      :notified = notified!(other_product, "sp-1", now)
      ProductNotifications.subscribe(product.id)

      assert :ok = ConnectionRefusals.clear(product.id, "sp-1")
      assert_receive %Broadcast{event: "resolved"}

      left = [{product.id, "sp-2"}, {other_product.id, "sp-1"}]
      assert ConnectionRefusal |> select([r], {r.product_id, r.subject}) |> Repo.all() |> Enum.sort() == left

      assert Notification |> select([n], {n.product_id, n.event_key}) |> Repo.all() |> Enum.sort() ==
               Enum.map(left, fn {product_id, subject} -> {product_id, "wrong_device_clock-#{subject}"} end)
    end

    test "the wait starts again once the device has connected", %{product: product, now: now} do
      :waiting = ConnectionRefusals.record(refusal(product, "sp-1"), minutes_ago(now, 10))
      :ok = ConnectionRefusals.clear(product.id, "sp-1")

      assert :waiting = ConnectionRefusals.record(refusal(product, "sp-1"), now)
    end

    test "is quiet when there's nothing to clear", %{product: product} do
      ProductNotifications.subscribe(product.id)

      assert :ok = ConnectionRefusals.clear(product.id, "sp-1")
      refute_receive %Broadcast{}, 50
    end
  end

  describe "delete_ended/1" do
    test "deletes what ended over a day ago, unless its notification is still up", %{product: product, now: now} do
      long_ago = minutes_ago(now, 25 * 60)
      :waiting = ConnectionRefusals.record(refusal(product, "gone"), long_ago)
      :notified = notified!(product, "dismissed", long_ago)
      Repo.delete_all(Notification)
      :notified = notified!(product, "shown", long_ago)
      :waiting = ConnectionRefusals.record(refusal(product, "recent"), now)

      assert :ok = DeleteEndedConnectionRefusals.perform(%Oban.Job{args: %{}})

      assert ConnectionRefusal |> select([r], r.subject) |> Repo.all() |> Enum.sort() == ["recent", "shown"]
    end

    test "takes back a notification that names no device, which connecting never would", %{product: product, now: now} do
      unnamed = fn key ->
        %{
          product_id: product.id,
          kind: :wrong_shared_secret,
          subject: key,
          identifier: nil,
          metadata: %{key: key}
        }
      end

      long_ago = minutes_ago(now, 25 * 60)

      for {key, at} <- [{"nhp_ended", long_ago}, {"nhp_ongoing", now}] do
        :waiting = ConnectionRefusals.record(unnamed.(key), minutes_ago(at, 10))
        :notified = ConnectionRefusals.record(unnamed.(key), at)
      end

      ProductNotifications.subscribe(product.id)

      assert :ok = ConnectionRefusals.delete_ended()
      assert_receive %Broadcast{event: "resolved"}

      assert %{subject: "nhp_ongoing"} = Repo.one!(ConnectionRefusal)
      assert %{event_key: "wrong_shared_secret-nhp_ongoing"} = Repo.one!(Notification)
    end
  end
end

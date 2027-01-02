defmodule NervesHub.Devices.RefusedAttemptsTest do
  use NervesHub.DataCase, async: true
  use AssertEventually, timeout: 2000, interval: 50

  alias NervesHub.Devices.RefusedAttempts
  alias NervesHub.Fixtures

  @start ~U[2026-11-17 08:00:00Z]

  defp at(minutes), do: DateTime.add(@start, minutes, :minute)

  defp attempts(from, until, attrs \\ %{}) do
    Map.merge(
      %{
        from: at(from),
        until: at(until),
        count: 1,
        kind: :wrong_device_clock,
        key: "",
        key_identifier: "",
        clock_offset_seconds: -420
      },
      attrs
    )
  end

  defp secret(from, until, attrs \\ %{}) do
    attempts(from, until, Map.merge(%{kind: :wrong_shared_secret, clock_offset_seconds: nil}, attrs))
  end

  describe "stretches/1" do
    test "puts attempts less than 10 minutes apart in one stretch" do
      assert [first, second] =
               RefusedAttempts.stretches([attempts(30, 30), attempts(0, 4), attempts(13, 15), attempts(40, 41)])
               |> Enum.map(&{&1.from, &1.until})
               |> Enum.take(2)

      assert first == {at(0), at(15)}
      assert second == {at(30), at(30)}
    end

    test "says which lasted 10 minutes" do
      stretches = RefusedAttempts.stretches([attempts(0, 5), attempts(8, 10), attempts(60, 69)])
      assert Enum.map(stretches, & &1.lasting?) == [true, false]
    end

    test "has none without attempts" do
      assert RefusedAttempts.stretches([]) == []
    end
  end

  describe "between/3" do
    test "keeps the attempts that began in between, and whether the whole stretch lasted" do
      stretches = RefusedAttempts.stretches([attempts(0, 5), attempts(8, 10), attempts(14, 16)])

      assert [%{lasting?: true} = cut] = RefusedAttempts.between(stretches, at(6), at(12))
      assert {cut.from, cut.until} == {at(8), at(10)}

      assert RefusedAttempts.between(stretches, nil, nil) == stretches
      assert RefusedAttempts.between(stretches, at(17), nil) == []
    end
  end

  describe "reasons/1" do
    test "counts each reason across stretches, with the clock's latest offset" do
      stretches =
        RefusedAttempts.stretches([
          secret(0, 5, %{count: 3}),
          attempts(6, 20, %{count: 9, clock_offset_seconds: -400}),
          attempts(60, 90, %{count: 20, clock_offset_seconds: -460})
        ])

      assert [
               %{kind: :wrong_shared_secret, count: 3},
               %{kind: :wrong_device_clock, count: 29, clock_offset_seconds: -460} = clock
             ] = RefusedAttempts.reasons(stretches)

      assert {clock.from, clock.until} == {at(6), at(90)}
    end

    test "tells secrets apart by their key" do
      stretches = RefusedAttempts.stretches([secret(0, 5, %{key: "nhp_one"}), secret(6, 9, %{key: "nhp_two"})])
      assert stretches |> RefusedAttempts.reasons() |> Enum.map(& &1.key) == ["nhp_one", "nhp_two"]
    end
  end

  describe "parts/1" do
    test "cuts a stretch where its reason changed" do
      [stretch] = RefusedAttempts.stretches([secret(0, 20), attempts(22, 30)])
      assert RefusedAttempts.parts(stretch) == [{at(0), at(22)}, {at(22), at(30)}]
    end

    test "keeps reasons refused side by side together" do
      [stretch] = RefusedAttempts.stretches([secret(0, 20), attempts(5, 12), attempts(25, 30)])
      assert RefusedAttempts.parts(stretch) == [{at(0), at(30)}]
    end
  end

  describe "load/3" do
    setup do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user)
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user)
      firmware = Fixtures.firmware_fixture(org_key, product)
      now = DateTime.utc_now()

      %{
        device: Fixtures.device_fixture(org, product, firmware),
        other_device: Fixtures.device_fixture(org, product, firmware),
        now: now,
        ago: fn minutes -> DateTime.add(now, -minutes, :minute) end
      }
    end

    defp loaded(device, from, until), do: device |> RefusedAttempts.load(from, until) |> RefusedAttempts.stretches()

    test "reads the device's attempts over the time asked for", context do
      %{device: device, other_device: other_device, now: now, ago: ago} = context

      :ok = Fixtures.refused_attempts_fixture(device, Enum.map(60..40//-1, ago))
      :ok = Fixtures.refused_attempts_fixture(device, [ago.(300)])
      :ok = Fixtures.refused_attempts_fixture(other_device, [ago.(50)])

      assert_eventually([%{lasting?: true}] = loaded(device, ago.(180), now))

      [stretch] = loaded(device, ago.(180), now)
      assert {stretch.from, stretch.until} == {ago.(60), ago.(40)}

      assert [%{kind: :wrong_device_clock, count: 21, clock_offset_seconds: -420}] =
               RefusedAttempts.reasons([stretch])
    end

    test "goes back to where a stretch under way began", %{device: device, now: now, ago: ago} do
      # Five hours of attempts with a quiet half hour before them, read from
      # three hours ago. The reason changed before then.
      :ok = Fixtures.refused_attempts_fixture(device, Enum.map(400..331//-3, ago))
      :ok = Fixtures.refused_attempts_fixture(device, Enum.map(300..242//-2, ago), %{kind: "wrong_shared_secret"})
      :ok = Fixtures.refused_attempts_fixture(device, Enum.map(240..2//-2, ago))

      assert_eventually([%{lasting?: true}] = loaded(device, ago.(180), now))

      [stretch] = loaded(device, ago.(180), now)
      assert {stretch.from, stretch.until} == {ago.(300), ago.(2)}

      assert [%{kind: :wrong_shared_secret, count: 30}, %{kind: :wrong_device_clock, count: 120}] =
               RefusedAttempts.reasons([stretch])
    end

    test "leaves out a stretch that ended before the time asked for", %{device: device, now: now, ago: ago} do
      :ok = Fixtures.refused_attempts_fixture(device, Enum.map(240..195//-1, ago))
      :ok = Fixtures.refused_attempts_fixture(device, [ago.(179)])

      assert_eventually([%{lasting?: false}] = loaded(device, ago.(180), now))
      assert [%{attempts: [%{count: 1}]}] = loaded(device, ago.(180), now)
    end

    test "keeps a kind this release doesn't know without naming it", %{device: device, now: now, ago: ago} do
      :ok = Fixtures.refused_attempts_fixture(device, [ago.(20)], %{kind: "made_up_later"})
      assert_eventually([%{attempts: [%{kind: nil, count: 1}]}] = loaded(device, ago.(180), now))
    end
  end
end

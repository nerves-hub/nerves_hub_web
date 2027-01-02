defmodule NervesHub.DeviceFilesTest do
  @moduledoc """
  What a device is told when it asks to send a file, and what's kept of it.

  Storage is real here: local disk, under the test environment's upload folder.
  How it's reached is `NervesHub.Uploads.SignedUploadsTest`'s subject, so these
  put files where an upload would have.
  """

  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts
  alias NervesHub.AuditLogs
  alias NervesHub.DeviceFiles
  alias NervesHub.DeviceFiles.DeviceFile
  alias NervesHub.Devices
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.PubSub
  alias NervesHub.Fixtures
  alias NervesHub.Products
  alias NervesHub.Repo
  alias NervesHub.Uploads
  alias NervesHub.Workers.CheckDeviceFile
  alias NervesHub.Workers.CheckOverdueDeviceFiles
  alias NervesHub.Workers.DeleteDeviceFiles
  alias NervesHub.Workers.DeleteExpiredDeviceFiles

  @content "watchdog reset\n"
  @sha256 :sha256 |> :crypto.hash(@content) |> Base.encode16(case: :lower)

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)

    on_exit(fn -> File.rm_rf!(Uploads.File.path("device_files/#{device.id}")) end)

    %{user: user, org: org, product: product, firmware: firmware, device: device}
  end

  defp payload(attrs) do
    Map.merge(
      %{"ref" => "app-log", "name" => "app.log", "size" => byte_size(@content), "sha256" => @sha256},
      attrs
    )
  end

  defp request(device, attrs \\ %{}), do: DeviceFiles.request(device.id, payload(attrs))

  # The same request again, and what the job that asks storage answers.
  defp ask_again(device, attrs \\ %{}) do
    assert request(device, attrs) == :checking
    check(device, file(device, attrs["ref"] || "app-log"), :request)
  end

  defp uploaded(device, file) do
    assert DeviceFiles.uploaded(device.id, %{"file_id" => file.id}) == :checking
    check(device, file, :uploaded)
  end

  defp check(device, file, asked) do
    assert_enqueued(worker: CheckDeviceFile, args: %{file_id: file.id, device_id: device.id, asked: asked})
    DeviceFiles.check(device.id, file.id, asked)
  end

  defp file(device, ref), do: Repo.get_by(DeviceFile, device_id: device.id, ref: ref)

  defp put_in_storage(file, content \\ @content) do
    path = file |> DeviceFile.storage_key() |> Uploads.File.path()
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp in_storage?(file), do: match?({:ok, _size}, file |> DeviceFile.storage_key() |> Uploads.fetch_size())

  defp store(device, ref) do
    {:upload, file, _signed, _expires_in} = request(device, %{"ref" => ref})
    put_in_storage(file)
    {:stored, file} = uploaded(device, file)
    file
  end

  # As the job that settles overdue uploads does, when nothing arrived.
  defp fail(file) do
    file |> Ecto.Changeset.change(check_at: DateTime.add(DateTime.utc_now(), -1)) |> Repo.update!()
    assert %{failed: 1} = DeviceFiles.check_overdue()
    Repo.reload!(file)
  end

  # What the storage limit is compared with, which has to be what adding up every
  # file that counts comes to.
  defp storage_used(org) do
    total = Repo.reload!(org).file_storage_used

    assert total ==
             DeviceFile
             |> where([f], f.org_id == ^org.id and f.status in [:uploading, :stored])
             |> select([f], type(coalesce(sum(f.size), 0), :integer))
             |> Repo.one()

    total
  end

  defp set_limits(org, limits) do
    {:ok, org} = Accounts.set_org_file_limits(org, limits)
    org
  end

  # As though everything about the file happened this much earlier.
  defp age(file, amount, unit) do
    times = [:asked_at, :accepted_at, :url_expires_at, :check_at, :stored_at, :failed_at, :inserted_at]

    changes =
      for field <- times, at = Map.fetch!(file, field), do: {field, DateTime.add(at, -amount, unit)}

    file |> Ecto.Changeset.change(changes) |> Repo.update!()
  end

  defp refusal(answer) do
    assert {:refused, refusal} = answer
    refusal
  end

  describe "asking to send a file" do
    test "gives the device a URL for it, and keeps what it said", %{device: device, org: org, product: product} do
      made_at = DateTime.utc_now() |> DateTime.add(-90) |> DateTime.truncate(:second)

      answer =
        request(device, %{
          "content_type" => "text/plain",
          "created_at" => DateTime.to_iso8601(made_at),
          "metadata" => %{"reason" => "watchdog"}
        })

      assert {:upload, file, %{url: url, headers: headers}, 3600} = answer
      assert url =~ DeviceFile.storage_key(file)
      assert headers["content-type"] == "text/plain"

      file = Repo.reload!(file)
      assert %{status: :uploading, ref: "app-log", name: "app.log", size: 15, sha256: @sha256} = file
      assert %{content_type: "text/plain", metadata: %{"reason" => "watchdog"}} = file
      assert DateTime.compare(file.made_at, made_at) == :eq
      assert {file.org_id, file.product_id} == {org.id, product.id}
      assert DateTime.diff(file.url_expires_at, file.accepted_at) == 3600
      assert DateTime.diff(file.check_at, file.url_expires_at) == 3600
    end

    test "gives a large file an hour more for each 200 MB", %{device: device} do
      {:upload, file, _signed, _expires_in} = request(device, %{"size" => 1_000_000_000})
      assert DateTime.diff(file.check_at, file.url_expires_at, :hour) == 6
    end

    test "tells the device's page", %{device: device} do
      :ok = PubSub.subscribe(device.id)
      request(device)
      assert_receive %{event: "files:updated"}
    end

    test "belongs to where the device is now, not where its connection says", context do
      %{device: device, user: user, org: org} = context
      other = Fixtures.product_fixture(user, org, %{name: "Moved here"})
      {:ok, _device} = Devices.move(device, other, user)

      {:upload, file, _signed, _expires_in} = request(device)
      assert file.product_id == other.id
    end

    test "is refused when a required field is missing or malformed", %{device: device} do
      for {field, values} <- %{
            "ref" => [nil, "", 1, String.duplicate("a", 65), "nul\0", <<255>>],
            "name" => [nil, "", "a/b", "a\\b", "a\nb", "..", String.duplicate("a", 256), <<255>>],
            "size" => [nil, 0, -1, "15", 1.5, 9_223_372_036_854_775_808],
            "sha256" => [nil, "", String.upcase(@sha256), @sha256 <> "\n", "abc"]
          },
          value <- values do
        expected = if field == "ref", do: %{reason: :invalid}, else: %{reason: :invalid, ref: "app-log"}
        assert refusal(request(device, %{field => value})) == expected, "#{field} #{inspect(value)}"
      end

      assert refusal(DeviceFiles.request(device.id, "not a map")) == %{reason: :invalid}
      refute DeviceFiles.any?(device)
    end

    test "leaves out an optional field it can't use", %{device: device} do
      far_ahead = DateTime.utc_now() |> DateTime.add(2, :hour) |> DateTime.to_iso8601()
      long_ago = DateTime.utc_now() |> DateTime.add(-31, :day) |> DateTime.to_iso8601()

      unusable = [
        %{"content_type" => "text/html\r\nx-amz-acl: public-read"},
        %{"content_type" => "plain"},
        %{"content_type" => 1},
        %{"created_at" => far_ahead},
        %{"created_at" => long_ago},
        %{"created_at" => "yesterday"},
        %{"metadata" => "text"},
        %{"metadata" => %{"a" => String.duplicate("a", 5000)}},
        %{"metadata" => %{"a" => "nul\0"}}
      ]

      for {attrs, index} <- Enum.with_index(unusable) do
        # A device has three unfinished uploads at most.
        Repo.delete_all(DeviceFile)
        {:upload, file, signed, _expires_in} = request(device, Map.put(attrs, "ref", "file-#{index}"))
        assert %{content_type: nil, made_at: nil, metadata: metadata} = file
        assert metadata == %{}
        assert signed.headers["content-type"] == "application/octet-stream"
      end
    end
  end

  describe "asking again" do
    setup %{device: device} do
      {:upload, file, _signed, _expires_in} = request(device)
      %{upload: file}
    end

    test "for an unfinished file gives the same file another URL", %{device: device, upload: file} do
      file = age(file, 50, :minute)
      assert {:upload, again, _signed, 3600} = ask_again(device)
      assert again.id == file.id
      assert DateTime.after?(again.check_at, file.check_at)
      # It took its place in the day's limit when it was first accepted.
      assert again.accepted_at == file.accepted_at
    end

    test "finds a file that arrived without the device hearing", %{device: device, upload: file} do
      put_in_storage(file)
      assert {:stored, %{id: id, status: :stored}} = ask_again(device)
      assert id == file.id
    end

    test "for a stored file says so, without asking storage", %{device: device, upload: file} do
      put_in_storage(file)
      {:stored, _file} = uploaded(device, file)
      assert {:stored, %{id: id}} = request(device)
      assert id == file.id
    end

    test "with another size or checksum is a conflict", %{device: device, upload: file} do
      for attrs <- [%{"size" => 16}, %{"sha256" => String.duplicate("a", 64)}] do
        assert refusal(request(device, attrs)) == %{reason: :ref_conflict, ref: "app-log"}
      end

      assert Repo.reload!(file).size == 15
    end

    test "under a ref another device uses is a file of its own", context do
      %{org: org, product: product, firmware: firmware, upload: file} = context
      other = Fixtures.device_fixture(org, product, firmware)
      assert {:upload, theirs, _signed, _expires_in} = request(other)
      assert theirs.id != file.id
    end

    test "replaces what arrived at the wrong size", %{device: device, upload: file} do
      put_in_storage(file, "short")
      assert {:upload, %{status: :uploading}, _signed, _expires_in} = ask_again(device)
      refute in_storage?(file)
    end

    test "for a file deleted while storage was asked says nothing", %{device: device, upload: file} do
      Repo.delete!(file)
      assert DeviceFiles.check(device.id, file.id, :request) == :none
    end
  end

  describe "saying it's sent" do
    setup %{device: device} do
      {:upload, file, _signed, _expires_in} = request(device)
      %{upload: file}
    end

    test "stores a file that's there at the right size", %{device: device, upload: file} do
      :ok = PubSub.subscribe(device.id)
      put_in_storage(file)
      assert {:stored, %{status: :stored, stored_at: %DateTime{}}} = uploaded(device, file)
      assert_receive %{event: "files:updated"}
    end

    test "leaves a file that isn't there as it is", %{device: device, upload: file} do
      assert refusal(uploaded(device, file)) == %{reason: :not_received, ref: "app-log", file_id: file.id}
      assert Repo.reload!(file).status == :uploading
    end

    test "fails and deletes a file of the wrong size", %{device: device, upload: file} do
      put_in_storage(file, "short")
      assert refusal(uploaded(device, file)) == %{reason: :size_mismatch, ref: "app-log", file_id: file.id}
      assert %{status: :failed, reason: :size_mismatch} = Repo.reload!(file)
      refute in_storage?(file)
    end

    test "is refused for a file that isn't the device's own", context do
      %{org: org, product: product, firmware: firmware, upload: file} = context
      other = Fixtures.device_fixture(org, product, firmware)

      for payload <- [%{"file_id" => file.id}, %{"file_id" => "nope"}, %{"file_id" => 1}, %{}, nil] do
        assert refusal(DeviceFiles.uploaded(other.id, payload)) == %{reason: :invalid}
      end

      refute_enqueued(worker: CheckDeviceFile)
    end
  end

  describe "an organization's limits" do
    test "are unlimited until they're set, up to what one upload can be", %{device: device, org: org} do
      assert DeviceFiles.limits(org.id) == %{
               file_size_limit: nil,
               file_daily_limit: nil,
               file_storage_limit: nil,
               file_record_days_to_keep: nil
             }

      assert {:upload, _file, _signed, _expires_in} = request(device, %{"size" => 5_000_000_000})

      assert refusal(request(device, %{"ref" => "huge", "size" => 5_000_000_001})) ==
               %{reason: :too_large, ref: "huge", max_size: 5_000_000_000}
    end

    test "refuse a file over the size limit, and record it", %{device: device, org: org} do
      set_limits(org, %{file_size_limit: 14})
      assert refusal(request(device)) == %{reason: :too_large, ref: "app-log", max_size: 14}

      assert %{status: :refused, reason: :too_large, limit: 14, refused_count: 1, size: 15, accepted_at: nil} =
               file(device, "app-log")
    end

    test "let a device trim a refused file and ask under the same ref", %{device: device, org: org} do
      set_limits(org, %{file_size_limit: 14})
      request(device)
      request(device)
      assert %{id: id, refused_count: 2} = file(device, "app-log")

      assert {:upload, %{id: ^id, status: :uploading, reason: nil, limit: nil, size: 10}, _signed, _expires_in} =
               request(device, %{"size" => 10, "sha256" => String.duplicate("b", 64)})
    end

    test "count the files one device sends in a day", %{device: device, org: org} = context do
      set_limits(org, %{file_daily_limit: 2})
      first = device |> store("one") |> age(20, :hour)
      store(device, "two")

      assert %{reason: :daily_limit, ref: "three", max_files: 2, retry_after: retry_after} =
               refusal(request(device, %{"ref" => "three"}))

      # When the first is a day old.
      assert_in_delta retry_after, 4 * 60 * 60, 5

      # Asking about a file that has its place doesn't need another.
      assert {:stored, _file} = request(device, %{"ref" => "two"})
      # Nor does another device.
      other = Fixtures.device_fixture(org, context.product, context.firmware)
      assert {:upload, _file, _signed, _expires_in} = request(other)

      age(first, 5, :hour)
      assert {:upload, %{refused_count: 1}, _signed, _expires_in} = request(device, %{"ref" => "three"})
    end

    test "of none let nothing through", %{device: device, org: org} do
      set_limits(org, %{file_daily_limit: 0})
      assert %{reason: :daily_limit, max_files: 0, retry_after: 86_400} = refusal(request(device))
      set_limits(org, %{file_daily_limit: nil, file_storage_limit: 0})
      assert %{reason: :storage_full} = refusal(request(device))
      set_limits(org, %{file_storage_limit: nil, file_size_limit: 0})
      assert %{reason: :too_large, max_size: 0} = refusal(request(device))
    end

    test "count what every product has stored and is sending", %{device: device, org: org, user: user} = context do
      set_limits(org, %{file_storage_limit: 40})
      store(device, "one")

      %{product: product} = other_product(context)
      other = Fixtures.device_fixture(org, product, context.firmware)
      assert {:upload, _file, _signed, _expires_in} = request(other)

      assert refusal(request(device, %{"ref" => "two"})) == %{reason: :storage_full, ref: "two", retry_after: 3600}
      assert DeviceFiles.usage(product) == %{product: 15, org: 30}

      # A file that's deleted gives its room back.
      {:ok, _file} = DeviceFiles.delete(user, device, file(device, "one"))
      assert {:upload, _file, _signed, _expires_in} = request(device, %{"ref" => "two"})
    end

    test "check a failed file again, all but the daily one", %{device: device, org: org} do
      {:upload, file, _signed, _expires_in} = request(device)
      fail(file)

      set_limits(org, %{file_storage_limit: 10, file_daily_limit: 1})

      assert refusal(ask_again(device)) ==
               %{reason: :storage_full, ref: "app-log", file_id: file.id, retry_after: 3600}

      assert %{status: :failed, reason: :not_received} = Repo.reload!(file)

      set_limits(org, %{file_storage_limit: nil})
      assert {:upload, %{id: id, status: :uploading, reason: nil}, _signed, _expires_in} = ask_again(device)
      assert id == file.id
    end

    test "fit a file that takes the last of the storage, and not a byte more", %{device: device, org: org} do
      set_limits(org, %{file_storage_limit: 15})
      assert %{reason: :storage_full} = refusal(request(device, %{"size" => 16}))
      assert storage_used(org) == 0

      assert {:upload, _file, _signed, _expires_in} = request(device)
      assert storage_used(org) == 15
    end

    test "lifted from an org loaded before they were set are lifted", %{org: org} do
      {:ok, _org} = Accounts.set_org_file_limits(org, %{file_size_limit: 14, file_daily_limit: 3})
      {:ok, _org} = Accounts.set_org_file_limits(org, %{file_size_limit: nil})
      assert %{file_size_limit: nil, file_daily_limit: 3} = DeviceFiles.limits(org.id)
    end

    test "can't be below zero, in the database either", %{org: org} do
      fields = [:file_size_limit, :file_daily_limit, :file_storage_limit, :file_record_days_to_keep]

      for field <- fields do
        assert {:error, %{errors: [{^field, _error}]}} = Accounts.set_org_file_limits(org, %{field => -1})
      end

      assert {:error, _changeset} = Accounts.set_org_file_limits(org, %{file_record_days_to_keep: 0})

      assert_raise Postgrex.Error, ~r/file_record_days_to_keep_at_least_one/, fn ->
        Repo.update_all(Accounts.Org, set: [file_record_days_to_keep: 0])
      end
    end
  end

  describe "what an organization has stored" do
    test "is counted from when a file is accepted until it fails or is deleted", context do
      %{device: device, org: org, user: user} = context
      {:upload, file, _signed, _expires_in} = request(device)
      assert storage_used(org) == 15

      # Another URL for the same file takes no more.
      assert {:upload, _file, _signed, _expires_in} = ask_again(device)
      assert storage_used(org) == 15

      # Failing gives the room back, once.
      fail(file)
      assert storage_used(org) == 0
      put_in_storage(file, "short")
      assert %{reason: :size_mismatch} = refusal(uploaded(device, file))
      assert storage_used(org) == 0

      # Trying again takes it, and so does one that turns out to be there.
      assert {:upload, _file, _signed, _expires_in} = ask_again(device)
      assert storage_used(org) == 15
      file |> Repo.reload!() |> fail()
      put_in_storage(file)
      assert {:stored, file} = uploaded(device, file)
      assert storage_used(org) == 15

      # Asking about a stored file changes nothing.
      assert {:stored, _file} = request(device)
      assert storage_used(org) == 15

      {:ok, _file} = DeviceFiles.delete(user, device, file)
      assert storage_used(org) == 0
    end

    test "isn't changed by a file that's refused, until it's accepted", context do
      %{device: device, org: org, user: user} = context
      set_limits(org, %{file_size_limit: 10})
      assert %{reason: :too_large} = refusal(request(device))
      assert storage_used(org) == 0

      set_limits(org, %{file_size_limit: nil})
      assert {:upload, file, _signed, _expires_in} = request(device)
      assert storage_used(org) == 15

      # A failed one has given its room back already.
      {:ok, _file} = DeviceFiles.delete(user, device, fail(file))
      assert storage_used(org) == 0
    end

    test "goes down as files pass their product's setting, for each organization", context do
      %{device: device, org: org, product: product, user: user, firmware: firmware} = context
      other_org = Fixtures.org_fixture(user, %{name: "elsewhere"})
      other_product = Fixtures.product_fixture(user, other_org, %{name: "Elsewhere"})
      other_device = Fixtures.device_fixture(other_org, other_product, firmware)

      for {device, ref} <- [{device, "one"}, {device, "two"}, {other_device, "three"}] do
        device |> store(ref) |> age(31, :day)
      end

      store(device, "new")
      assert {storage_used(org), storage_used(other_org)} == {45, 15}

      assert DeviceFiles.delete_expired() == %{files: 3, records: 0}
      assert {storage_used(org), storage_used(other_org)} == {15, 0}
      assert DeviceFiles.usage(product) == %{product: 15, org: 15}
    end

    test "goes down with a device that's permanently deleted", %{device: device, org: org} do
      store(device, "one")
      assert {:upload, _file, _signed, _expires_in} = request(device, %{"ref" => "two"})
      assert storage_used(org) == 30

      {:ok, _device} = Devices.destroy_device(device)
      assert storage_used(org) == 0
    end
  end

  test "a device has three unfinished uploads at most, and no record of a fourth", %{device: device} do
    for ref <- ["one", "two", "three"], do: {:upload, _file, _signed, _expires_in} = request(device, %{"ref" => ref})
    assert refusal(request(device, %{"ref" => "four"})) == %{reason: :too_many, ref: "four"}
    refute file(device, "four")

    put_in_storage(file(device, "one"))
    {:stored, _file} = uploaded(device, file(device, "one"))
    assert {:upload, _file, _signed, _expires_in} = request(device, %{"ref" => "four"})
  end

  describe "a device that's refused over and over" do
    setup %{device: device, org: org} do
      set_limits(org, %{file_size_limit: 10})
      now = DateTime.utc_now()

      rows =
        for number <- 1..100 do
          %{
            id: Ecto.UUID.generate(version: 7),
            device_id: device.id,
            org_id: device.org_id,
            product_id: device.product_id,
            ref: "sample-#{number}",
            name: "sample-#{number}.bin",
            size: 15,
            status: :refused,
            reason: :too_large,
            limit: 10,
            refused_count: 1,
            asked_at: DateTime.add(now, -number),
            inserted_at: DateTime.add(now, -number),
            updated_at: now
          }
        end

      Repo.insert_all(DeviceFile, rows)
      :ok
    end

    defp together(device) do
      DeviceFile |> where([f], f.device_id == ^device.id and is_nil(f.ref)) |> order_by(:inserted_at) |> Repo.all()
    end

    test "is counted together past 100 in a day, in a record for each reason", %{device: device, org: org} do
      for ref <- ["a", "b", "b"] do
        assert %{reason: :too_large, ref: ^ref, max_size: 10} = refusal(request(device, %{"ref" => ref}))
      end

      set_limits(org, %{file_size_limit: nil, file_daily_limit: 0})
      assert %{reason: :daily_limit} = refusal(request(device, %{"ref" => "c"}))

      assert [
               %{reason: :too_large, refused_count: 3, name: nil, size: nil, limit: 10},
               %{reason: :daily_limit, refused_count: 1}
             ] = together(device)

      assert DeviceFiles.summary(device).counts == %{all: 102, refused: 102, stored: 0, uploading: 0, failed: 0}
    end

    test "still updates the record of a file that has one", %{device: device} do
      request(device, %{"ref" => "sample-1"})
      assert file(device, "sample-1").refused_count == 2
      assert together(device) == []
    end

    test "starts another count after a day, and records of its own once there's room", %{device: device} do
      request(device, %{"ref" => "a"})
      device |> together() |> hd() |> age(25, :hour)
      request(device, %{"ref" => "b"})
      assert [%{refused_count: 1}, %{refused_count: 1}] = together(device)

      device |> file("sample-100") |> age(1, :day)
      request(device, %{"ref" => "c"})
      assert %{name: "app.log", refused_count: 1} = file(device, "c")
      assert length(together(device)) == 2
    end
  end

  describe "uploads that have had long enough" do
    test "are stored or failed by what's in storage", %{device: device} do
      for ref <- ["here", "missing", "short"], do: request(device, %{"ref" => ref})
      put_in_storage(file(device, "here"))
      put_in_storage(file(device, "short"), "short")

      # Not yet.
      assert DeviceFiles.check_overdue() == %{stored: 0, failed: 0, unanswered: 0}

      for ref <- ["here", "missing", "short"], do: device |> file(ref) |> age(2, :hour)
      assert DeviceFiles.check_overdue() == %{stored: 1, failed: 2, unanswered: 0}

      assert %{status: :stored} = file(device, "here")
      assert %{status: :failed, reason: :not_received, failed_at: %DateTime{}} = file(device, "missing")
      assert %{status: :failed, reason: :size_mismatch} = file(device, "short")
      refute in_storage?(file(device, "short"))

      assert DeviceFiles.check_overdue() == %{stored: 0, failed: 0, unanswered: 0}
    end

    test "are settled by the job that runs every five minutes, which tells the page", %{device: device} do
      request(device)
      device |> file("app-log") |> age(2, :hour)
      :ok = PubSub.subscribe(device.id)

      assert perform_job(CheckOverdueDeviceFiles, %{}) == :ok
      assert %{status: :failed} = file(device, "app-log")
      assert_receive %{event: "files:updated"}
    end
  end

  describe "deleting" do
    test "a file deletes what's stored, now and once no upload can still be running", context do
      %{device: device, user: user} = context
      file = store(device, "one")
      key = DeviceFile.storage_key(file)

      assert {:ok, _file} = DeviceFiles.delete(user, device, file)
      refute DeviceFiles.any?(device)
      assert DeviceFiles.delete(user, device, file) == {:error, :not_found}

      assert [later, now] =
               all_enqueued(worker: DeleteDeviceFiles) |> Enum.sort_by(& &1.scheduled_at, {:desc, DateTime})

      assert now.args == %{"keys" => [key]}
      assert later.args == %{"keys" => [key]}
      assert_in_delta DateTime.diff(later.scheduled_at, file.check_at), 0, 1

      assert perform_job(DeleteDeviceFiles, now.args) == :ok
      refute in_storage?(file)
      assert perform_job(DeleteDeviceFiles, later.args) == :ok

      assert [%{kind: :file_deleted, description: description}] = AuditLogs.logs_for(device)
      assert description =~ "deleted app.log from NervesHub"
    end

    test "a file whose URL has long expired deletes it once", %{device: device, user: user} do
      file = device |> store("one") |> age(2, :day)
      {:ok, _file} = DeviceFiles.delete(user, device, file)
      assert [_only] = all_enqueued(worker: DeleteDeviceFiles)
    end

    test "a refused file's record has nothing in storage to delete", %{device: device, user: user, org: org} do
      set_limits(org, %{file_size_limit: 10})
      request(device)
      assert {:ok, _file} = DeviceFiles.delete(user, device, file(device, "app-log"))
      refute_enqueued(worker: DeleteDeviceFiles)
      assert [%{description: description}] = AuditLogs.logs_for(device)
      assert description =~ "deleted the record of app.log, which was refused, from NervesHub"
    end

    test "isn't for a file that's uploading, or another device's", context do
      %{device: device, user: user, org: org, product: product, firmware: firmware} = context
      {:upload, file, _signed, _expires_in} = request(device)
      assert DeviceFiles.delete(user, device, file) == {:error, :not_found}

      stored = store(device, "one")
      other = Fixtures.device_fixture(org, product, firmware)
      assert DeviceFiles.delete(user, other, stored) == {:error, :not_found}
      assert Repo.reload!(stored)
    end

    test "a device permanently deletes its files with it", %{device: device} do
      file = store(device, "one")
      {:upload, unfinished, _signed, _expires_in} = request(device, %{"ref" => "two"})
      keys = Enum.sort([DeviceFile.storage_key(file), DeviceFile.storage_key(unfinished)])

      {:ok, _device} = Devices.destroy_device(Repo.get!(Device, device.id))

      assert Repo.aggregate(DeviceFile, :count) == 0
      assert [_now, _later] = jobs = all_enqueued(worker: DeleteDeviceFiles)
      for job <- jobs, do: assert(Enum.sort(job.args["keys"]) == keys)
    end
  end

  test "a device's files go with it to another organization", context do
    %{device: device, user: user, org: org, product: product} = context
    file = store(device, "one")
    {:upload, failed, _signed, _expires_in} = request(device, %{"ref" => "failed"})
    fail(failed)
    other = Fixtures.org_fixture(user, %{name: "elsewhere"})
    new_product = Fixtures.product_fixture(user, other, %{name: "New home"})

    # Even where there's no room for them.
    set_limits(other, %{file_storage_limit: 0})
    {:ok, _device} = Devices.move(device, new_product, user)
    assert {storage_used(org), storage_used(other)} == {0, 15}

    assert %{org_id: org_id, product_id: product_id} = moved = Repo.reload!(file)
    assert {org_id, product_id} == {other.id, new_product.id}
    assert in_storage?(moved)
    assert DeviceFiles.usage(product) == %{product: 0, org: 0}
    assert DeviceFiles.usage(new_product) == %{product: 15, org: 15}
  end

  test "a device's files go with it to another product, and its organization has as many", context do
    %{device: device, user: user, org: org, product: product} = context
    store(device, "one")
    %{product: other} = other_product(context)

    {:ok, _device} = Devices.move(device, other, user)
    assert storage_used(org) == 15
    assert DeviceFiles.usage(product) == %{product: 0, org: 15}
    assert DeviceFiles.usage(other) == %{product: 15, org: 15}
  end

  describe "what's been kept for long enough" do
    setup %{device: device, org: org} do
      stored = store(device, "stored")
      {:upload, failed, _signed, _expires_in} = request(device, %{"ref" => "failed"})
      failed = fail(failed)

      set_limits(org, %{file_size_limit: 10})
      request(device, %{"ref" => "refused"})
      set_limits(org, %{file_size_limit: nil})

      for file <- [stored, failed, file(device, "refused")], do: age(file, 10, :day)
      :ok
    end

    defp refs(device),
      do: DeviceFile |> where(device_id: ^device.id) |> order_by(:ref) |> select([f], f.ref) |> Repo.all()

    test "is nothing, by default", %{device: device} do
      assert DeviceFiles.delete_expired() == %{files: 0, records: 0}
      assert refs(device) == ["failed", "refused", "stored"]
      refute_enqueued(worker: DeleteDeviceFiles)
    end

    test "is a stored file past its product's setting, and what came late for a failed one", context do
      %{device: device, product: product} = context
      stored = file(device, "stored")
      {:ok, _product} = Products.update_product(product, %{device_file_days_to_keep: 9})

      assert DeviceFiles.delete_expired() == %{files: 1, records: 0}
      assert refs(device) == ["failed", "refused"]
      assert %DateTime{} = file(device, "failed").storage_cleared_at

      keys = for job <- all_enqueued(worker: DeleteDeviceFiles), key <- job.args["keys"], do: key

      assert Enum.sort(keys) ==
               Enum.sort([DeviceFile.storage_key(stored), DeviceFile.storage_key(file(device, "failed"))])

      # Once.
      assert DeviceFiles.delete_expired() == %{files: 0, records: 0}
      assert length(all_enqueued(worker: DeleteDeviceFiles)) == 2
    end

    test "is a failed or refused record past its organization's limit, when it has one", context do
      %{device: device, org: org} = context
      set_limits(org, %{file_record_days_to_keep: 9})
      assert DeviceFiles.delete_expired() == %{files: 0, records: 2}
      assert refs(device) == ["stored"]
    end

    test "goes with the job that runs every hour", %{device: device, product: product} do
      {:ok, _product} = Products.update_product(product, %{device_file_days_to_keep: 9})

      assert perform_job(DeleteExpiredDeviceFiles, %{}) == :ok
      assert refs(device) == ["failed", "refused"]
    end

    test "has a date, or none", %{device: device, org: org, product: product} do
      limits = DeviceFiles.limits(org.id)
      stored = file(device, "stored")
      refused = file(device, "refused")

      assert DeviceFiles.kept_until(stored, product, limits) == DateTime.add(stored.stored_at, 30, :day)
      assert DeviceFiles.kept_until(refused, product, limits) == nil

      assert DeviceFiles.kept_until(refused, product, %{limits | file_record_days_to_keep: 5}) ==
               DateTime.add(refused.asked_at, 5, :day)
    end
  end

  describe "a device's list" do
    test "is newest first, by status, a page at a time", %{device: device} do
      device |> store("old") |> age(2, :day)
      device |> store("new") |> age(1, :day)
      {:upload, _file, _signed, _expires_in} = request(device, %{"ref" => "uploading"})

      refs = fn status, page ->
        {files, _meta} = DeviceFiles.list(device, status, %{page: page, page_size: 2})
        Enum.map(files, & &1.ref)
      end

      assert refs.(:all, 1) == ["uploading", "new"]
      assert refs.(:all, 2) == ["old"]
      assert refs.(:stored, 1) == ["new", "old"]
      assert refs.(:failed, 1) == []

      assert DeviceFiles.summary(device) == %{
               counts: %{all: 3, stored: 2, uploading: 1, failed: 0, refused: 0},
               stored_bytes: 30
             }
    end

    test "gives one file, for its own device", %{device: device} = context do
      file = store(device, "one")
      other = Fixtures.device_fixture(context.org, context.product, context.firmware)

      assert {:ok, %{ref: "one"}} = DeviceFiles.fetch(device, file.id)
      assert DeviceFiles.fetch(other, file.id) == {:error, :not_found}
      assert DeviceFiles.fetch(device, "nope") == {:error, :not_found}
    end

    test "only a stored file downloads", %{device: device} do
      file = store(device, "one")
      assert {:ok, url} = DeviceFiles.download_url(file)
      assert url =~ DeviceFile.storage_key(file)

      {:upload, unfinished, _signed, _expires_in} = request(device, %{"ref" => "two"})
      assert DeviceFiles.download_url(unfinished) == {:error, :not_stored}
    end
  end

  defp other_product(%{user: user, org: org}) do
    %{product: Fixtures.product_fixture(user, org, %{name: "Another"})}
  end
end

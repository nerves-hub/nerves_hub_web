defmodule NervesHub.Extensions.FileUploadsTest do
  @moduledoc """
  The messages of the files extension. What each answer should be is
  `NervesHub.DeviceFilesTest`'s subject.
  """

  # Not async: it turns the extension off for the instance.
  use NervesHub.DataCase, async: false

  import ExUnit.CaptureLog

  alias NervesHub.DeviceFiles.DeviceFile
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Extensions
  alias NervesHub.Extensions.FileUploads
  alias NervesHub.Extensions.PubSub
  alias NervesHub.Extensions.State
  alias NervesHub.Fixtures
  alias NervesHub.Repo
  alias NervesHub.Workers.CheckDeviceFile

  @request %{"ref" => "app-log", "name" => "app.log", "size" => 15, "sha256" => String.duplicate("a", 64)}

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)

    state = State.new(%DeviceInfo{device_id: device.id, org_id: org.id, product_id: product.id})
    %{device: device, state: state}
  end

  defp push(event, payload, state) do
    {_state, effects} = FileUploads.handle_in(event, payload, state)
    effects
  end

  test "is only offered where the instance has turned it on" do
    assert Extensions.advertisement()["file_uploads"] == ["0.1.0"]
    assert :file_uploads in Extensions.offered()

    Application.put_env(:nerves_hub, :device_files_enabled, false)
    on_exit(fn -> Application.put_env(:nerves_hub, :device_files_enabled, true) end)

    refute Map.has_key?(Extensions.advertisement(), "file_uploads")
    refute :file_uploads in Extensions.offered()
    assert :components in Extensions.offered()
  end

  test "sends nothing as it attaches", %{state: state} do
    assert FileUploads.attach(state) == {state, []}
  end

  test "answers a request with where to send the file", %{state: state, device: device} do
    assert [{:push, "file_uploads:upload", payload}] = push("request", @request, state)
    %DeviceFile{id: id} = Repo.get_by!(DeviceFile, device_id: device.id)

    assert %{"ref" => "app-log", "file_id" => ^id, "method" => "PUT", "expires_in" => 3600} = payload
    assert %{"url" => "http" <> _, "headers" => %{"if-none-match" => "*"}} = payload
    # It goes to the device as JSON or MsgPack.
    assert JSON.decode!(JSON.encode!(payload)) == payload
  end

  test "answers a refusal with why", %{state: state} do
    assert push("request", %{@request | "size" => 6_000_000_000}, state) ==
             [
               {:push, "file_uploads:refused",
                %{"ref" => "app-log", "reason" => "too_large", "max_size" => 5_000_000_000}}
             ]

    assert push("uploaded", %{"file_id" => Ecto.UUID.generate()}, state) ==
             [{:push, "file_uploads:refused", %{"reason" => "invalid"}}]
  end

  test "answers later when storage has to be asked", %{state: state, device: device} do
    push("request", @request, state)
    %{id: id} = Repo.get_by!(DeviceFile, device_id: device.id)
    assert push("uploaded", %{"file_id" => id}, state) == []

    PubSub.subscribe_device(device.id)
    assert [job] = all_enqueued(worker: CheckDeviceFile)
    assert perform_job(CheckDeviceFile, job.args) == :ok

    payload = %{"ref" => "app-log", "file_id" => id, "reason" => "not_received"}
    assert_receive {FileUploads, {:answer, "file_uploads:refused", ^payload} = message}
    assert FileUploads.handle_info(message, state) == {state, [{:push, "file_uploads:refused", payload}]}
  end

  test "holds a device to a message a second, before the database is read", %{state: state} do
    for _ <- 1..FileUploads.max_burst(), do: push("request", %{}, state)

    assert [{:push, "file_uploads:refused", refused}] = push("request", @request, state)
    assert %{"reason" => "rate_limited", "ref" => "app-log", "retry_after" => retry_after} = refused
    assert retry_after >= 1
    assert Repo.aggregate(DeviceFile, :count) == 0

    id = Ecto.UUID.generate()

    assert [{:push, _event, %{"reason" => "rate_limited", "file_id" => ^id}}] =
             push("uploaded", %{"file_id" => id}, state)
  end

  test "logs a message the contract doesn't have", %{state: state} do
    assert capture_log(fn -> assert push("delete", %{}, state) == [] end) =~ "sent file_uploads delete"
  end
end

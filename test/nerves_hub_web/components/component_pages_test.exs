defmodule NervesHubWeb.Components.ComponentPagesTest do
  use ExUnit.Case, async: true

  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ComponentUpdates.ComponentStatus
  alias NervesHub.Devices.DeviceComponent
  alias NervesHubWeb.Components.ComponentPages

  @digest "sha256:9f2c6e1d" <> String.duplicate("0", 52) <> "4b07"

  describe "the versions an update takes a component from and to" do
    test "are a container's tag and the image's label, not the digest it fills" do
      web = %DeviceComponent{namespace: "container", versions: %{"image" => "2.6.0", "image_digest" => @digest}}
      image = %ComponentArtifact{format: :image_reference, key: "image_digest", version: @digest, label: "2.6.1"}

      assert ComponentPages.main_version?(web, image)
      assert ComponentPages.current_version(web, image) == "2.6.0"
      assert ComponentPages.new_version(image) == "2.6.1"
      assert ComponentPages.new_version(%{image | label: nil}) == "sha256:9f2c6e1d…4b07"
    end

    test "are of the key it updates, for anything else" do
      lock = %DeviceComponent{namespace: "zwave", versions: %{"firmware" => "2.3.0", "keypad_config" => "7"}}
      keypad = %ComponentArtifact{format: :binary, key: "keypad_config", version: "8"}
      firmware = %{keypad | key: "firmware", version: "2.4.0"}

      refute ComponentPages.main_version?(lock, keypad)
      assert ComponentPages.current_version(lock, keypad) == "7"
      assert ComponentPages.main_version?(lock, firmware)
      assert ComponentPages.current_version(lock, firmware) == "2.3.0"
      assert ComponentPages.current_version(lock, %{keypad | key: "pin_codes"}) == nil
    end
  end

  describe "failure_text/1" do
    test "gives the device's reason, and its own words where it sent any" do
      assert ComponentPages.failure_text(%ComponentStatus{reason: :rolled_back}) == "Rolled back"

      assert ComponentPages.failure_text(%ComponentStatus{reason: :download_failed, detail: "no route to host"}) ==
               "Couldn't download it: no route to host"
    end

    test "gives what the component reported when it was installed and didn't take" do
      status = %ComponentStatus{reported_version: "1.4.2", detail: "ok"}
      assert ComponentPages.failure_text(status) == "Installed, then still reported 1.4.2"

      assert ComponentPages.failure_text(%{status | reported_version: @digest}) ==
               "Installed, then still reported sha256:9f2c6e1d…4b07"
    end
  end

  test "reason_label/1 has words for every reason a device can give" do
    for reason <- ComponentStatus.reasons(), reason != :other do
      refute ComponentPages.reason_label(reason) == "Failed", "#{reason} has no label"
    end

    assert ComponentPages.reason_label(:other) == "Failed"
    assert ComponentPages.reason_label(nil) == "Failed"
  end
end

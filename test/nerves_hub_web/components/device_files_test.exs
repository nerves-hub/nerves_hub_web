defmodule NervesHubWeb.Components.DeviceFilesTest do
  use ExUnit.Case, async: true

  alias NervesHub.DeviceFiles.DeviceFile
  alias NervesHubWeb.Components.DeviceFiles

  test "a size is in the largest unit it fills, and never rounds up to a thousand" do
    assert DeviceFiles.size(0) == "0 B"
    assert DeviceFiles.size(999) == "999 B"
    assert DeviceFiles.size(1000) == "1 KB"
    assert DeviceFiles.size(412_300) == "412 KB"
    assert DeviceFiles.size(999_499) == "999 KB"
    assert DeviceFiles.size(999_500) == "1.0 MB"
    assert DeviceFiles.size(18_400_000) == "18.4 MB"
    assert DeviceFiles.size(999_949_999) == "999.9 MB"
    assert DeviceFiles.size(999_950_000) == "1.0 GB"
    assert DeviceFiles.size(3_100_000_000) == "3.1 GB"
    assert DeviceFiles.size(999_950_000_000) == "1.0 TB"
  end

  test "a limit has no decimal place when it's a whole number" do
    assert DeviceFiles.limit(100_000_000) == "100 MB"
    assert DeviceFiles.limit(5_000_000_000) == "5 GB"
    assert DeviceFiles.limit(2_500_000) == "2.5 MB"
  end

  test "a type is named where it's a common one, whatever follows it" do
    assert DeviceFiles.type_label(%DeviceFile{content_type: "text/plain; charset=utf-8"}) == "Plain text"
    assert DeviceFiles.type_label(%DeviceFile{content_type: "IMAGE/PNG"}) == "PNG image"
    assert DeviceFiles.type_label(%DeviceFile{content_type: "application/x-thing"}) == "application/x-thing"
    assert DeviceFiles.type_label(%DeviceFile{content_type: nil}) == "Type not given"
  end

  test "an SVG isn't shown as an image, since it can hold a script" do
    assert DeviceFiles.image?(%DeviceFile{content_type: "image/png"})
    assert DeviceFiles.image?(%DeviceFile{content_type: "image/jpeg; q=1"})
    refute DeviceFiles.image?(%DeviceFile{content_type: "image/svg+xml"})
    refute DeviceFiles.image?(%DeviceFile{content_type: "text/html"})
    refute DeviceFiles.image?(%DeviceFile{content_type: nil})
  end

  test "every reason a file isn't here has a sentence" do
    for reason <- Ecto.Enum.values(DeviceFile, :reason) do
      assert is_binary(DeviceFiles.why(%DeviceFile{reason: reason, limit: 50}))
    end

    assert DeviceFiles.why(%DeviceFile{reason: :too_large, limit: 100_000_000}) == "Over the 100 MB limit for one file"

    assert DeviceFiles.why(%DeviceFile{reason: :daily_limit, limit: 1}) ==
             "This device has already sent its 1 file for the day"

    assert DeviceFiles.why(%DeviceFile{reason: nil}) == nil
  end
end

defmodule NervesHub.Devices.DeviceMetricKey do
  @moduledoc """
  A metric name a device has reported, and the day it last did.

  Written only by `NervesHub.Devices.MetricKeys`, which explains what the rows
  are for and when they are written.
  """

  use Ecto.Schema

  alias NervesHub.Devices.Device

  @type t :: %__MODULE__{}

  @primary_key false
  schema "device_metric_keys" do
    belongs_to(:device, Device, primary_key: true)

    field(:key, :string, primary_key: true)
    field(:last_reported_on, :date)
  end
end

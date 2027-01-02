defmodule NervesHub.Devices.ConnectionRefusal do
  @moduledoc """
  A device, or a shared secret, that NervesHub keeps refusing a connection.

  One row per product, kind and subject, written by
  `NervesHub.Devices.ConnectionRefusals` and deleted once the device connects.
  It holds when the refusals began, which is what tells a device that can't
  connect from one that was refused once and then got in.
  """

  use Ecto.Schema

  alias NervesHub.Products.Notification
  alias NervesHub.Products.Product

  @type t :: %__MODULE__{}

  schema "device_connection_refusals" do
    belongs_to(:product, Product)

    # The kind of notification it becomes.
    field(:kind, Ecto.Enum, values: Notification.refusal_kinds())

    # What the refusals are counted by: a device's identifier, or a shared
    # secret's key.
    field(:subject, :string)

    # The device that was refused, whose connecting clears this. Not always
    # the subject: a key used by another device is counted by the key's own
    # device. `nil` when the refused device can't be named, which ends only
    # when the refusals stop.
    field(:identifier, :string)

    field(:first_refused_at, :utc_datetime)
    field(:last_refused_at, :utc_datetime)
    field(:notified_at, :utc_datetime)
  end
end

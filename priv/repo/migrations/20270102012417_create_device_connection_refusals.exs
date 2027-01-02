defmodule NervesHub.Repo.Migrations.CreateDeviceConnectionRefusals do
  use Ecto.Migration

  def change() do
    create table(:device_connection_refusals) do
      add(:product_id, references(:products, on_delete: :delete_all), null: false)

      add(:kind, :string, null: false)
      add(:subject, :string, null: false)
      # Null when the refused device can't be named.
      add(:identifier, :string)

      add(:first_refused_at, :utc_datetime, null: false)
      add(:last_refused_at, :utc_datetime, null: false)
      add(:notified_at, :utc_datetime)
    end

    create(unique_index(:device_connection_refusals, [:product_id, :kind, :subject]))

    # Looked up each time a device connects, to clear what it was refused for.
    create(index(:device_connection_refusals, [:product_id, :identifier]))
  end
end

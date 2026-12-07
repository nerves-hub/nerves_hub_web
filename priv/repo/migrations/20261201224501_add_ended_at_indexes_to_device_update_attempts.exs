defmodule NervesHub.Repo.Migrations.AddEndedAtIndexesToDeviceUpdateAttempts do
  @moduledoc """
  Indexes for reading update history by when attempts ended: a product's, for
  Insights and the firmware page, and a deployment group's, for its Stats tab.

  The deployment group's replaces the index on `deployment_id` alone, which it
  covers.
  """
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up() do
    create(index(:device_update_attempts, [:product_id, :ended_at], concurrently: true))
    create(index(:device_update_attempts, [:deployment_id, :ended_at], concurrently: true))

    drop(index(:device_update_attempts, [:deployment_id], concurrently: true))
  end

  def down() do
    create(index(:device_update_attempts, [:deployment_id], concurrently: true))

    drop(index(:device_update_attempts, [:deployment_id, :ended_at], concurrently: true))
    drop(index(:device_update_attempts, [:product_id, :ended_at], concurrently: true))
  end
end

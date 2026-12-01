defmodule NervesHub.Repo.Migrations.AddUnansweredUpdatePause do
  @moduledoc """
  An update that expires, or that the device comes back without, is held open
  for a pause before its outcome is recorded, so a report the device sends late
  can reopen it.

  `deployments.unanswered_update_pause_minutes` is how long the pause lasts.
  `device_update_attempts.pause_ends_at` is when an attempt's pause ends, and
  `recorded_at` when its outcome was recorded.

  Nodes still on the previous release record those outcomes at once and never
  set `pause_ends_at`, so nothing here records them a second time.
  """
  use Ecto.Migration

  def change() do
    alter table(:deployments) do
      add(:unanswered_update_pause_minutes, :integer, null: false, default: 15)
    end

    alter table(:device_update_attempts) do
      add(:pause_ends_at, :utc_datetime)
      add(:recorded_at, :utc_datetime)
    end

    create(index(:device_update_attempts, [:pause_ends_at], where: "pause_ends_at IS NOT NULL"))
  end
end

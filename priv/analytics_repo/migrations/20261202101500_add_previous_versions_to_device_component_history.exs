defmodule NervesHub.AnalyticsRepo.Migrations.AddPreviousVersionsToDeviceComponentHistory do
  use Ecto.Migration

  def change() do
    # A snapshot that moves several of a component's versions writes one
    # "version_changed" row, not one per version: `previous_versions` holds
    # each one that moved and what it moved from, and `versions` what they
    # all are now. One row per version let a snapshot of 500 components with
    # 16 versions each write 8,000 rows. Nothing was ever written to
    # `version_key` outside development.
    alter table(:device_component_history) do
      add(:previous_versions, :"Map(LowCardinality(String), String)")
      remove(:version_key, :"LowCardinality(String)")
    end
  end
end

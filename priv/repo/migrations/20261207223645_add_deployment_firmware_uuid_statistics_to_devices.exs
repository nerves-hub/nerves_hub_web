defmodule NervesHub.Repo.Migrations.AddDeploymentFirmwareUuidStatisticsToDevices do
  use Ecto.Migration

  def up() do
    execute("""
    CREATE STATISTICS IF NOT EXISTS devices_deployment_fw_uuid_stats (ndistinct)
      ON deployment_id, (firmware_metadata->>'uuid') FROM devices
    """)

    execute("ANALYZE devices")
  end

  def down() do
    execute("DROP STATISTICS IF EXISTS devices_deployment_fw_uuid_stats")
  end
end

defmodule NervesHub.RateLimit.UpdateReports do
  @moduledoc """
  How often one device's ignored firmware update reports are logged and counted
  (`NervesHub.FirmwareUpdates.status_update/4`).

  A device still downloading an update the server has moved on from reports on
  it every percent, and a device can send as many reports as it likes. One
  event a minute per device shows which devices and clients do it without a
  log line, and a query for the device's client, for every report.
  """

  use Hammer, backend: :atomic, algorithm: :token_bucket
end

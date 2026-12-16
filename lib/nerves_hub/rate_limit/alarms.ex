defmodule NervesHub.RateLimit.Alarms do
  @moduledoc """
  Budgets for a device's alarms. Two callers keep buckets here, under keys of
  their own:

    * `NervesHub.Extensions.Alarms` limits how often one device may send
      alarm events (`"alarms_device_<id>"`). See it for what happens to a
      message this denies.
    * `NervesHub.HealthDetections.AlarmDetector` limits how often it tells a
      product that a device raised more alarm names than it keeps
      (`"alarm_names_limit_<product_id>_<device_id>"`), since a device
      inventing names raises a new one with every message.

  Its own bucket, for the reason `NervesHub.Extensions.Metrics` gives for its
  own: a device in trouble raises alarms, reports errors and logs all at once,
  and none of them should starve the others.
  """

  use Hammer, backend: :atomic, algorithm: :token_bucket
end

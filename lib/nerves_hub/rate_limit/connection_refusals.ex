defmodule NervesHub.RateLimit.ConnectionRefusals do
  @moduledoc """
  How often one device's refused connections are recorded.

  A refused device retries for as long as it is switched on, often every few
  seconds. See `NervesHub.Devices.ConnectionRefusals` for the rate.
  """

  use Hammer, backend: :atomic, algorithm: :token_bucket
end

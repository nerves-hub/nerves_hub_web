defmodule NervesHub.RateLimit.Files do
  @moduledoc """
  Rate limiting for the `files` extension, as `NervesHub.RateLimit.Components`
  is for its own. See `NervesHub.Extensions.Files` for the numbers.
  """

  use Hammer, backend: :atomic, algorithm: :token_bucket
end

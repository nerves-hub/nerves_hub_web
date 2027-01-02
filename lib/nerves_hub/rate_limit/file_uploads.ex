defmodule NervesHub.RateLimit.FileUploads do
  @moduledoc """
  Rate limiting for the `file_uploads` extension, as `NervesHub.RateLimit.Components`
  is for its own. See `NervesHub.Extensions.FileUploads` for the numbers.
  """

  use Hammer, backend: :atomic, algorithm: :token_bucket
end

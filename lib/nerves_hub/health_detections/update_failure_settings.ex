defmodule NervesHub.HealthDetections.UpdateFailureSettings do
  @moduledoc """
  How a product's devices are judged for failing updates.

  A device is suspected the first time an update to it fails, and confirmed
  once `confirm_after` updates in a row have failed. A product whose members
  never changed it has the default (confirmed at 3 in a row), so `enabled`
  is true for every product until they turn it off.

  Stored in `products.update_failures`, which changes through
  `NervesHub.HealthDetections.save_update_failures/3` alone.
  """
  use Ecto.Schema

  import Ecto.Changeset

  @type t :: %__MODULE__{enabled: boolean(), confirm_after: pos_integer()}

  @primary_key false
  embedded_schema do
    field(:enabled, :boolean, default: true)
    field(:confirm_after, :integer, default: 3)
  end

  @doc "The fewest and most failures in a row a detection can be confirmed at."
  @spec confirm_range() :: Range.t()
  def confirm_range(), do: 2..20

  @doc "Checks the settings: confirmed at a number of failures in a row within `confirm_range/0`."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = settings, attrs) do
    fewest..most//_step = confirm_range()

    settings
    |> cast(attrs, [:enabled, :confirm_after])
    |> validate_required([:enabled, :confirm_after])
    |> validate_number(:confirm_after, greater_than_or_equal_to: fewest, less_than_or_equal_to: most)
  end
end

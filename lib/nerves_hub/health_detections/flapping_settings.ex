defmodule NervesHub.HealthDetections.FlappingSettings do
  @moduledoc """
  The numbers a product's devices are judged for flapping connections with.

  A device is suspected once it drops `drops` times within `window_minutes`,
  and confirmed if it's still dropping `confirm_minutes` after the drop that
  raised it. Its detection ends once it has held one connection for
  `hold_hours`. A product whose members never changed them has the defaults
  (3 drops in 60 minutes, confirmed after 90 minutes, ended after 2 hours),
  so `enabled` is true for every product until they turn it off.

  Stored in `products.flapping`, which changes through
  `NervesHub.HealthDetections.save_flapping/3` alone.
  """
  use Ecto.Schema

  import Ecto.Changeset

  @type t :: %__MODULE__{
          enabled: boolean(),
          drops: pos_integer(),
          window_minutes: pos_integer(),
          confirm_minutes: pos_integer(),
          hold_hours: pos_integer()
        }

  @windows [15, 30, 60, 120, 360]

  @primary_key false
  embedded_schema do
    field(:enabled, :boolean, default: true)
    field(:drops, :integer, default: 3)
    field(:window_minutes, :integer, default: 60)
    field(:confirm_minutes, :integer, default: 90)
    field(:hold_hours, :integer, default: 2)
  end

  @doc "The windows drops can be counted within, in minutes."
  @spec windows() :: [15 | 30 | 60 | 120 | 360, ...]
  def windows(), do: @windows

  @doc "Checks the settings: at least 2 drops, a window from `windows/0`, and the rest within a day or two."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = settings, attrs) do
    settings
    |> cast(attrs, [:enabled, :drops, :window_minutes, :confirm_minutes, :hold_hours])
    |> validate_required([:enabled, :drops, :window_minutes, :confirm_minutes, :hold_hours])
    |> validate_number(:drops, greater_than_or_equal_to: 2, less_than_or_equal_to: 100)
    |> validate_inclusion(:window_minutes, @windows)
    |> validate_number(:confirm_minutes, greater_than_or_equal_to: 5, less_than_or_equal_to: 1_440)
    |> validate_number(:hold_hours, greater_than_or_equal_to: 1, less_than_or_equal_to: 48)
  end
end

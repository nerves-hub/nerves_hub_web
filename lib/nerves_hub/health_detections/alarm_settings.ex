defmodule NervesHub.HealthDetections.AlarmSettings do
  @moduledoc """
  How a product's devices' alarms are kept as detections, and what each one
  counts as toward their health status.

  Every alarm a device raises opens an alarm detection
  (`NervesHub.HealthDetections.AlarmDetector`), suspected when it's raised
  and confirmed once it has stayed raised for `confirm_minutes` (0 confirms
  it at once), or at its third raise. It ends once the alarm has been clear
  for `clear_minutes`, and a raise before then carries it on.

  A confirmed one counts as its name's rule says (`counts_as/2`). A rule
  matches a name exactly, or matches every name that starts with what comes
  before its `*` when it ends in one. An exact rule wins over a prefix, and a
  longer prefix over a shorter one. A name no rule matches counts as
  `default`. A product whose members never changed them has no rules, a
  default of nothing, and 10 and 15 minutes.

  Stored in `products.alarms`, which changes through
  `NervesHub.HealthDetections.save_alarms/3` alone.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias NervesHub.HealthDetections.AlarmRule

  @type level() :: :none | :warning | :unhealthy

  @type t :: %__MODULE__{
          default: level(),
          confirm_minutes: non_neg_integer(),
          clear_minutes: pos_integer(),
          rules: [AlarmRule.t()]
        }

  @max_rules 50

  @primary_key false
  embedded_schema do
    field(:default, Ecto.Enum, values: [:none, :warning, :unhealthy], default: :none)
    field(:confirm_minutes, :integer, default: 10)
    field(:clear_minutes, :integer, default: 15)
    embeds_many(:rules, AlarmRule, on_replace: :delete)
  end

  @doc "The most rules a product can have."
  @spec max_rules() :: 50
  def max_rules(), do: @max_rules

  @doc """
  Checks the settings: minutes within a day, at most `max_rules/0` rules,
  each valid (`AlarmRule.changeset/2`) and no two for the same name.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = settings, attrs) do
    settings
    |> cast(attrs, [:default, :confirm_minutes, :clear_minutes])
    |> validate_required([:default, :confirm_minutes, :clear_minutes])
    |> validate_number(:confirm_minutes, greater_than_or_equal_to: 0, less_than_or_equal_to: 1_440)
    |> validate_number(:clear_minutes, greater_than_or_equal_to: 1, less_than_or_equal_to: 1_440)
    |> cast_embed(:rules, with: &AlarmRule.changeset/2, sort_param: :rules_sort, drop_param: :rules_drop)
    |> validate_length(:rules, max: @max_rules)
    |> validate_unique_patterns()
  end

  defp validate_unique_patterns(changeset) do
    patterns =
      changeset
      |> get_field(:rules, [])
      |> Enum.map(& &1.pattern)
      |> Enum.reject(&is_nil/1)

    if length(patterns) == length(Enum.uniq(patterns)),
      do: changeset,
      else: add_error(changeset, :rules, "has more than one rule for the same name")
  end

  @doc """
  What an alarm named `name` counts as once confirmed: its rule's level, or
  `default` when no rule matches it.
  """
  @spec counts_as(t(), String.t()) :: level()
  def counts_as(%__MODULE__{} = settings, name) when is_binary(name) do
    case rule_for(settings, name) do
      %AlarmRule{counts_as: level} -> level
      nil -> settings.default
    end
  end

  @doc """
  The rule that decides what `name` counts as: one for it exactly, else the
  longest prefix it starts with, else nil.
  """
  @spec rule_for(t(), String.t()) :: AlarmRule.t() | nil
  def rule_for(%__MODULE__{rules: rules}, name) when is_binary(name) do
    Enum.find(rules, &(&1.pattern == name)) ||
      rules
      |> Enum.filter(&AlarmRule.prefix_of?(&1, name))
      |> Enum.max_by(&String.length(&1.pattern), fn -> nil end)
  end
end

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
  `default`. A product whose members never changed them has no rules of its
  own, a default of nothing, and 10 and 15 minutes.

  A rule can instead ignore the alarms it matches (`ignored?/2`): they open
  no detection at all. Every product also has the `built_in_rules/0`, kept
  in code rather than in its settings, which ignore
  `NervesHubLink.UpdateInProgress`: NervesHubLink raises it when a device
  is updating its firmware, so it says nothing an update's own progress
  doesn't. A product's own rule for a built-in's pattern takes its place
  (`rules/1`), and one that does the same as the built-in is dropped as it's
  saved. Built-ins don't count toward `max_rules/0`.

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

  # The rules every product has unless it has its own for the same pattern.
  @built_in_rules [
    %AlarmRule{pattern: "NervesHubLink.UpdateInProgress", counts_as: :none, ignore: true}
  ]

  @primary_key false
  embedded_schema do
    field(:default, Ecto.Enum, values: [:none, :warning, :unhealthy], default: :none)
    field(:confirm_minutes, :integer, default: 10)
    field(:clear_minutes, :integer, default: 15)
    embeds_many(:rules, AlarmRule, on_replace: :delete)
  end

  @doc "The most rules a product can have of its own, not counting `built_in_rules/0`."
  @spec max_rules() :: 50
  def max_rules(), do: @max_rules

  @doc """
  The rules every product has, unless it has its own for the same pattern:
  ignore `NervesHubLink.UpdateInProgress`, which NervesHubLink raises when
  a device is updating its firmware.
  """
  @spec built_in_rules() :: [AlarmRule.t()]
  def built_in_rules(), do: @built_in_rules

  @doc "The built-in rule for `pattern`, or nil."
  @spec built_in(String.t()) :: AlarmRule.t() | nil
  def built_in(pattern) when is_binary(pattern), do: Enum.find(@built_in_rules, &(&1.pattern == pattern))

  @doc """
  Every rule that applies to a product: its own, then each built-in it
  has no rule of its own for.
  """
  @spec rules(t()) :: [AlarmRule.t()]
  def rules(%__MODULE__{rules: rules}) do
    own = MapSet.new(rules, & &1.pattern)
    rules ++ Enum.reject(@built_in_rules, &MapSet.member?(own, &1.pattern))
  end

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
    |> drop_built_in_copies()
    |> validate_length(:rules, max: @max_rules)
    |> validate_unique_patterns()
  end

  # A rule of the product's own that does just what the built-in for its
  # pattern does is the built-in back again, so it isn't kept.
  defp drop_built_in_copies(changeset) do
    case get_change(changeset, :rules) do
      nil ->
        changeset

      rules ->
        kept =
          Enum.reject(rules, fn rule ->
            rule.valid? and copies_built_in?(apply_changes(rule))
          end)

        put_embed(changeset, :rules, kept)
    end
  end

  defp copies_built_in?(%AlarmRule{pattern: pattern} = rule) when is_binary(pattern) do
    case built_in(pattern) do
      %AlarmRule{} = built_in -> AlarmRule.choice(built_in) == AlarmRule.choice(rule)
      nil -> false
    end
  end

  defp copies_built_in?(%AlarmRule{}), do: false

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
  `default` when no rule matches it. An ignored one counts as `:none`.
  """
  @spec counts_as(t(), String.t()) :: level()
  def counts_as(%__MODULE__{} = settings, name) when is_binary(name) do
    case rule_for(settings, name) do
      %AlarmRule{counts_as: level} -> level
      nil -> settings.default
    end
  end

  @doc "Whether alarms named `name` are ignored: they open no detection."
  @spec ignored?(t(), String.t()) :: boolean()
  def ignored?(%__MODULE__{} = settings, name) when is_binary(name),
    do: match?(%AlarmRule{ignore: true}, rule_for(settings, name))

  @doc """
  The patterns of the rules that ignore alarms, built-ins included: every
  name `ignored?/2` is true for matches one of them, though a name one of
  them matches can still be kept by a rule that wins over it.
  """
  @spec ignore_patterns(t()) :: [String.t()]
  def ignore_patterns(%__MODULE__{} = settings),
    do: for(%AlarmRule{ignore: true} = rule <- rules(settings), do: rule.pattern)

  @doc """
  The rule that decides what `name` counts as, among the product's own
  and the built-ins (`rules/1`): one for it exactly, else the longest
  prefix it starts with, else nil.
  """
  @spec rule_for(t(), String.t()) :: AlarmRule.t() | nil
  def rule_for(%__MODULE__{} = settings, name) when is_binary(name), do: settings |> rules() |> find_rule(name)

  defp find_rule(rules, name) do
    Enum.find(rules, &(&1.pattern == name)) ||
      rules
      |> Enum.filter(&AlarmRule.prefix_of?(&1, name))
      |> Enum.max_by(&String.length(&1.pattern), fn -> nil end)
  end
end

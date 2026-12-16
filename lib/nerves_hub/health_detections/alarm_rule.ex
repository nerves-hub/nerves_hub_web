defmodule NervesHub.HealthDetections.AlarmRule do
  @moduledoc """
  One of a product's `NervesHub.HealthDetections.AlarmSettings` rules: what
  alarms with a name, or with names that start the same way, count as toward
  a device's health status once confirmed.

  `pattern` is an alarm's name as it's stored (without the `Elixir.` prefix
  the alarm handler adds), or the start of names followed by `*`, such as
  `SoilProbe.*`. A `*` anywhere else is part of the name.
  """
  use Ecto.Schema

  import Ecto.Changeset

  @type t :: %__MODULE__{pattern: String.t(), counts_as: :none | :warning | :unhealthy}

  # An alarm name is at most 255 characters, and a prefix is shorter.
  @max_length 255

  @primary_key false
  embedded_schema do
    field(:pattern, :string)
    field(:counts_as, Ecto.Enum, values: [:none, :warning, :unhealthy])
  end

  @doc "Checks a rule: a name or a prefix with something before its `*`, and what it counts as."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = rule, attrs) do
    rule
    |> cast(attrs, [:pattern, :counts_as])
    |> update_change(:pattern, &String.trim/1)
    |> validate_required([:pattern, :counts_as])
    |> validate_length(:pattern, max: @max_length)
    |> validate_change(:pattern, fn :pattern, pattern ->
      if pattern == "*", do: [pattern: "needs a name before the *"], else: []
    end)
  end

  @doc "Whether `rule` is a prefix (it ends in `*`)."
  @spec prefix?(t()) :: boolean()
  def prefix?(%__MODULE__{pattern: pattern}) when is_binary(pattern), do: String.ends_with?(pattern, "*")
  def prefix?(%__MODULE__{}), do: false

  @doc "The longest pattern a rule can have, as long as an alarm's name can be."
  @spec max_length() :: 255
  def max_length(), do: @max_length

  @doc "Whether `rule` is a prefix that `name` starts with."
  @spec prefix_of?(t(), String.t()) :: boolean()
  def prefix_of?(%__MODULE__{} = rule, name) when is_binary(name) do
    prefix?(rule) and String.starts_with?(name, prefix(rule))
  end

  @doc "What a prefix rule's names start with: its pattern without the `*` it ends in."
  @spec prefix(t()) :: String.t()
  def prefix(%__MODULE__{pattern: pattern}), do: without_star(pattern)

  @doc "What the names a rule with `pattern` covers start with, or nil when it's for one name."
  @spec pattern_prefix(String.t()) :: String.t() | nil
  def pattern_prefix(pattern) when is_binary(pattern) do
    if String.ends_with?(pattern, "*"), do: without_star(pattern)
  end

  defp without_star(pattern), do: binary_part(pattern, 0, byte_size(pattern) - 1)

  @doc "Whether `rule` decides what `name` counts as on its own: an exact rule for it, or a prefix it starts with."
  @spec matches?(t(), String.t()) :: boolean()
  def matches?(%__MODULE__{pattern: pattern} = rule, name), do: pattern == name or prefix_of?(rule, name)
end

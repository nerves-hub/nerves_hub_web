defmodule NervesHub.HealthDetections.AlarmRule do
  @moduledoc """
  One of a product's `NervesHub.HealthDetections.AlarmSettings` rules: what
  alarms with a name, or with names that start the same way, count as toward
  a device's health status once confirmed, or that they're ignored.

  `pattern` is an alarm's name as it's stored (without the `Elixir.` prefix
  the alarm handler adds), or the start of names followed by `*`, such as
  `SoilProbe.*`. A `*` anywhere else is part of the name.

  An ignored alarm (`ignore`) opens no detection at all: it's still stored
  and shown as raised, but never counts toward anything. Its `counts_as` is
  `:none`. It's a flag rather than a fourth level so that a node on an
  earlier release, which doesn't know it, still loads the rule during a
  deploy: an unknown `counts_as` would fail to load. A form gives the four
  choices as one value (`choice/1`), which `changeset/2` takes as
  `counts_as`.
  """
  use Ecto.Schema

  import Ecto.Changeset

  @type t :: %__MODULE__{pattern: String.t(), counts_as: :none | :warning | :unhealthy, ignore: boolean()}

  @typedoc "What a rule does to the alarms it matches: a level, or ignore them."
  @type choice() :: :none | :warning | :unhealthy | :ignore

  # An alarm name is at most 255 characters, and a prefix is shorter.
  @max_length 255

  @primary_key false
  embedded_schema do
    field(:pattern, :string)
    field(:counts_as, Ecto.Enum, values: [:none, :warning, :unhealthy])
    field(:ignore, :boolean, default: false)
  end

  @doc """
  Checks a rule: a name or a prefix with something before its `*`, and what
  it counts as. A `counts_as` of `"ignore"` (or `:ignore`) ignores the
  alarms it matches; any other `counts_as` stops ignoring them.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = rule, attrs) do
    rule
    |> cast(with_choice(attrs), [:pattern, :counts_as, :ignore])
    |> update_change(:pattern, &String.trim/1)
    |> validate_required([:pattern, :counts_as])
    |> validate_length(:pattern, max: @max_length, count: :codepoints)
    |> validate_change(:pattern, fn :pattern, pattern ->
      if pattern == "*", do: [pattern: "needs a name before the *"], else: []
    end)
  end

  # The four choices arrive as one `counts_as`: ignoring is the flag, with
  # nothing counted.
  defp with_choice(attrs) do
    case Enum.find(attrs, fn {key, _value} -> to_string(key) == "counts_as" end) do
      {key, value} when value in ["ignore", :ignore] -> Map.merge(attrs, %{key => :none, flag_key(key) => true})
      {key, _level} -> Map.put(attrs, flag_key(key), false)
      nil -> attrs
    end
  end

  defp flag_key(key) when is_atom(key), do: :ignore
  defp flag_key(_key), do: "ignore"

  @doc "What `rule` does to the alarms it matches: `:ignore`, or the level they count as."
  @spec choice(t()) :: choice()
  def choice(%__MODULE__{ignore: true}), do: :ignore
  def choice(%__MODULE__{counts_as: level}), do: level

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
end

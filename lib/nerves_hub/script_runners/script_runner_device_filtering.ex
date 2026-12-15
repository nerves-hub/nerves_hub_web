defmodule NervesHub.ScriptRunners.ScriptRunnerDeviceFiltering do
  @moduledoc """
  Filtering and sorting for one run's device results.

  Queries must join `devices` as `:device`, for the identifier.
  """
  import Ecto.Query

  alias NervesHub.ScriptRunners.ScriptRunnerDevice

  @spec build_filters(Ecto.Query.t(), %{optional(atom) => String.t()}) :: Ecto.Query.t()
  def build_filters(query, filters) do
    Enum.reduce(filters, query, fn {key, value}, query ->
      filter(query, filters, key, value)
    end)
  end

  @spec filter(Ecto.Query.t(), %{optional(atom) => String.t()}, atom, String.t()) :: Ecto.Query.t()
  def filter(query, filters, key, value)

  # Filter values are empty strings as default, they should be ignored.
  def filter(query, _filters, _key, "") do
    query
  end

  def filter(query, _filters, :identifier, value) do
    where(query, [device: d], ilike(d.identifier, ^"%#{value}%"))
  end

  # From the query string: matched against known statuses, unknown ones ignored.
  def filter(query, _filters, :status, value) do
    case Enum.find(ScriptRunnerDevice.statuses(), &(to_string(&1) == value)) do
      nil -> query
      status -> where(query, [srd], srd.status == ^status)
    end
  end

  # Ignore any undefined filter, so a stale bookmarked URL does not 500.
  def filter(query, _filters, _key, _value) do
    query
  end

  @doc """
  Sort a run's device results. Status sorts alphabetically, not by lifecycle.
  Ends on the row id, which is unique, so offset paging is stable.
  """
  @spec sort(Ecto.Query.t(), {atom(), atom()}) :: Ecto.Query.t()
  def sort(query, {direction, :identifier}) do
    query
    |> order_by([device: d], [{^direction, d.identifier}])
    |> order_by([srd], asc: srd.id)
  end

  def sort(query, {direction, field}) do
    query
    |> order_by([srd], [{^direction, field(srd, ^field)}])
    |> order_by([device: d], asc: d.identifier)
    |> order_by([srd], asc: srd.id)
  end
end

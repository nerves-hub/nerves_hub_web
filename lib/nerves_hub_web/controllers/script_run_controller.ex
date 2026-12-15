defmodule NervesHubWeb.ScriptRunController do
  @moduledoc """
  Script run downloads, streamed in chunks rather than built in memory.
  """

  use NervesHubWeb, :controller

  alias __MODULE__.CSV
  alias NervesHub.ScriptRunners

  # Output and identifiers come from devices, so a cell starting with a formula
  # character gets a `'` prefix rather than running when the file is opened in
  # a spreadsheet. See https://owasp.org/www-community/attacks/CSV_Injection.
  NimbleCSV.define(
    __MODULE__.CSV,
    Keyword.merge(NimbleCSV.RFC4180.options(),
      escape_formula: %{["@", "+", "-", "=", "\t", "\r"] => "'"},
      moduledoc: false
    )
  )

  plug(:require_membership)
  plug(:require_every_device)
  # Device output can hold credentials; as for running a script on one device.
  plug(:require_permission, :"support_script:run")

  @doc """
  A run's device results as a CSV, named with the export time since a running
  run's export changes.
  """
  def export(%{assigns: %{current_scope: scope}} = conn, %{"script_run_id" => id}) do
    run = ScriptRunners.get_by_id!(scope, id)

    conn =
      conn
      |> put_resp_content_type("text/csv")
      |> put_resp_header("content-disposition", ~s[attachment; filename="#{export_filename(run)}"])
      |> send_chunked(:ok)

    {:ok, conn} = chunk(conn, CSV.dump_to_iodata([ScriptRunners.export_csv_header()]))

    {:ok, conn} =
      ScriptRunners.export_reducer(run, conn, fn conn, line ->
        chunk(conn, CSV.dump_to_iodata([line]))
      end)

    conn
  end

  # "<run-name-slug>-<UTC timestamp>.csv".
  defp export_filename(run) do
    taken_at =
      DateTime.utc_now()
      |> DateTime.truncate(:second)
      |> Calendar.strftime("%Y-%m-%d_%H%M%S")

    "#{slug(run.name)}-#{taken_at}.csv"
  end

  # Run names are free text.
  defp slug(name) do
    name
    |> String.replace(~r/[^A-Za-z0-9]+/, "-")
    |> String.trim("-")
    |> String.downcase()
    |> case do
      "" -> "script-run"
      slug -> slug
    end
  end
end

defmodule NervesHub.Extensions.ProductExtensionsSetting do
  @behaviour Access

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field(:health, :boolean, default: false)
    field(:metrics, :boolean, default: false)
    field(:alarms, :boolean, default: false)
    field(:geo, :boolean, default: false)
    field(:local_shell, :boolean, default: false)
    field(:logging, :boolean, default: false)
    field(:network_identity, :boolean, default: false)
    field(:error_reports, :boolean, default: false)
    field(:components, :boolean, default: false)
    field(:file_uploads, :boolean, default: false)
  end

  def changeset(setting, params) do
    setting
    |> cast(params, [
      :health,
      :metrics,
      :alarms,
      :geo,
      :local_shell,
      :logging,
      :network_identity,
      :error_reports,
      :components,
      :file_uploads
    ])
  end

  @impl Access
  defdelegate fetch(struct, key), to: Map
  @impl Access
  defdelegate pop(data, key), to: Map
  @impl Access
  defdelegate get_and_update(data, key, function), to: Map
end

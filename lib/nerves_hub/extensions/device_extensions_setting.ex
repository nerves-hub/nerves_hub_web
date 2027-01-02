defmodule NervesHub.Extensions.DeviceExtensionsSetting do
  @behaviour Access

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field(:health, :boolean, default: true)
    field(:metrics, :boolean, default: true)
    field(:alarms, :boolean, default: true)
    field(:geo, :boolean, default: true)
    field(:local_shell, :boolean, default: true)
    field(:logging, :boolean, default: true)
    field(:network_identity, :boolean, default: true)
    field(:error_reports, :boolean, default: true)
    field(:components, :boolean, default: true)
    field(:file_uploads, :boolean, default: true)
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

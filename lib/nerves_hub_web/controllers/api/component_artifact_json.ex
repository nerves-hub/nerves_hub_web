defmodule NervesHubWeb.API.ComponentArtifactJSON do
  @moduledoc false

  def index(%{component_artifacts: artifacts}) do
    %{data: for(artifact <- artifacts, do: artifact(artifact))}
  end

  defp artifact(artifact) do
    %{
      uuid: artifact.uuid,
      namespace: artifact.namespace,
      vendor: artifact.vendor,
      model: artifact.model,
      key: artifact.key,
      version: artifact.version,
      label: artifact.label,
      notes: artifact.notes,
      format: artifact.format,
      filename: artifact.filename,
      size: artifact.size,
      sha256: artifact.sha256,
      inserted_at: artifact.inserted_at
    }
  end
end

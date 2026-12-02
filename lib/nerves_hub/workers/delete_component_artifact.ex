defmodule NervesHub.Workers.DeleteComponentArtifact do
  @moduledoc """
  Deletes a component artifact's file once its row is gone
  (`NervesHub.ComponentArtifacts.delete/1`).
  """
  use Oban.Worker,
    queue: :delete_file,
    max_attempts: 5

  alias NervesHub.ComponentArtifacts

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"storage_key" => storage_key}}) do
    if ComponentArtifacts.file_in_use?(storage_key) do
      :ok
    else
      NervesHub.Uploads.delete(storage_key)
    end
  end
end

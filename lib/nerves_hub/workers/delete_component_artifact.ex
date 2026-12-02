defmodule NervesHub.Workers.DeleteComponentArtifact do
  @moduledoc """
  Deletes a component artifact's file once its row is gone
  (`NervesHub.ComponentArtifacts.delete/1`).
  """
  use Oban.Worker,
    queue: :delete_file,
    max_attempts: 5

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"storage_key" => storage_key}}) do
    NervesHub.Uploads.delete(storage_key)
  end
end

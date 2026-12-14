defmodule NervesHub.Repo.Migrations.AddPendingEmailIndexToInvites do
  @moduledoc """
  Finds the invites waiting on an email address, which a signed in user's pages
  count as they mount, for the dot on their avatar.

  Accepted and declined invites are kept but never looked up by address, so
  only the ones still waiting are indexed.
  """
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up() do
    create(
      index(:invites, [:email],
        name: :invites_pending_email_index,
        where: "accepted = false AND declined_at IS NULL",
        concurrently: true
      )
    )
  end

  def down() do
    drop(index(:invites, [:email], name: :invites_pending_email_index, concurrently: true))
  end
end

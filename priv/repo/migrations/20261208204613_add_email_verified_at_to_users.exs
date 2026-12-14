defmodule NervesHub.Repo.Migrations.AddEmailVerifiedAtToUsers do
  use Ecto.Migration

  # Left empty for every existing account: `confirmed_at` was set for all of
  # them when it was added, and an address could be moved onto an account
  # without confirming it before email changes needed confirming, so nothing on
  # record proves an existing account reads its address's mail.
  def change() do
    alter table(:users) do
      add(:email_verified_at, :naive_datetime)
    end
  end
end

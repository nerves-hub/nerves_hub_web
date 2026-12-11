defmodule NervesHub.Repo.Migrations.AddAnomaliesToProducts do
  use Ecto.Migration

  def change() do
    # Whether the product's devices are judged for anomalies, and who sees
    # them: `off`, `preview` or `on` (`NervesHub.Anomalies`).
    alter table(:products) do
      add(:anomalies, :text, null: false, default: "off")
    end
  end
end

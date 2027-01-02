defmodule NervesHub.Repo.Migrations.CreateDeviceFiles do
  use Ecto.Migration

  def change() do
    # What an organization's devices may send and keep. Null is unlimited. They
    # can be set with plain SQL as well as through `NervesHub.Accounts`, so the
    # database checks them too.
    alter table(:orgs) do
      add(:file_size_limit, :bigint)
      add(:file_daily_limit, :integer)
      add(:file_storage_limit, :bigint)
      add(:file_record_days_to_keep, :integer)

      # The bytes its devices have stored and are sending, kept as they change so
      # the storage limit is checked without adding them up.
      add(:file_storage_used, :bigint, null: false, default: 0)
    end

    create(constraint(:orgs, :file_size_limit_not_negative, check: "file_size_limit >= 0"))
    create(constraint(:orgs, :file_daily_limit_not_negative, check: "file_daily_limit >= 0"))
    create(constraint(:orgs, :file_storage_limit_not_negative, check: "file_storage_limit >= 0"))

    # The daily limit is counted from the records, so they have to last a day.
    create(constraint(:orgs, :file_record_days_to_keep_at_least_one, check: "file_record_days_to_keep >= 1"))

    alter table(:products) do
      add(:device_file_days_to_keep, :integer, null: false, default: 30)
    end

    create(constraint(:products, :device_file_days_to_keep_at_least_one, check: "device_file_days_to_keep >= 1"))

    create table(:device_files, primary_key: false) do
      add(:id, :uuid, primary_key: true)

      # None of these cascade: a row deleted that way would leave its file in
      # storage with nothing pointing to it.
      add(:org_id, references(:orgs), null: false)
      add(:product_id, references(:products), null: false)
      add(:device_id, references(:devices), null: false)

      # Null, with everything else the device said about a file, on a record that
      # counts refusals together.
      add(:ref, :text)
      add(:name, :text)
      add(:size, :bigint)
      add(:sha256, :text)
      add(:content_type, :text)
      add(:made_at, :utc_datetime_usec)
      add(:metadata, :map, null: false, default: %{})

      add(:status, :text, null: false)
      add(:reason, :text)
      add(:limit, :bigint)
      add(:refused_count, :integer, null: false, default: 0)

      add(:asked_at, :utc_datetime_usec, null: false)
      add(:accepted_at, :utc_datetime_usec)
      add(:url_expires_at, :utc_datetime_usec)
      add(:check_at, :utc_datetime_usec)
      add(:stored_at, :utc_datetime_usec)
      add(:failed_at, :utc_datetime_usec)
      add(:storage_cleared_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:device_files, [:device_id, :ref]))

    # A device's list, newest first.
    create(
      index(:device_files, ["device_id", "(coalesce(stored_at, asked_at)) DESC", "id DESC"],
        name: :device_files_newest_index
      )
    )

    # How many refused records a device has added in the last day.
    create(index(:device_files, [:device_id, :inserted_at], where: "status = 'refused'"))
    # The daily limit.
    create(index(:device_files, [:device_id, :accepted_at]))
    # A device's unfinished uploads.
    create(index(:device_files, [:device_id], where: "status = 'uploading'", name: :device_files_unfinished_index))
    # Uploads that have had long enough.
    create(index(:device_files, [:check_at], where: "status = 'uploading'"))
    # The records an organization has kept for long enough.
    create(index(:device_files, [:org_id, :status, :asked_at]))
    # The files a product has, and what it has stored, summed from the index alone.
    create(index(:device_files, [:product_id, :status, :stored_at], include: [:size]))

    create(
      index(:device_files, [:product_id, :asked_at],
        where: "status = 'failed' AND storage_cleared_at IS NULL",
        name: :device_files_late_storage_index
      )
    )
  end
end

defmodule Memelex.Repo.Migrations.CreateTidbits do
  use Ecto.Migration

  def change do
    create table(:tidbits, primary_key: false) do
      add :uuid,       :string, primary_key: true
      add :title,      :string, null: false
      add :type,       :string, null: false
      add :data,       :text,   null: false, default: "{}"
      add :meta,       :text,   null: false, default: "{}"
      add :created,    :string, null: false
      add :modified,   :string
      add :creator,    :string
      add :modifier,   :string
      add :deleted,    :boolean, null: false, default: false
      add :deleted_at, :string
    end

    create index(:tidbits, [:type], where: "deleted = 0")
    create index(:tidbits, [:modified], where: "deleted = 0")

    create table(:tags, primary_key: false) do
      add :tidbit_uuid, references(:tidbits, column: :uuid, type: :string, on_delete: :delete_all),
        null: false
      add :tag, :string, null: false
    end

    create unique_index(:tags, [:tidbit_uuid, :tag])
    create index(:tags, [:tag])

    create table(:links, primary_key: false) do
      add :from_uuid, references(:tidbits, column: :uuid, type: :string, on_delete: :delete_all),
        null: false
      add :to_uuid, references(:tidbits, column: :uuid, type: :string, on_delete: :delete_all),
        null: false
      add :kind, :string
      add :created, :string, null: false
    end

    create unique_index(:links, [:from_uuid, :to_uuid, :kind])
    create index(:links, [:from_uuid])
    create index(:links, [:to_uuid])
  end
end

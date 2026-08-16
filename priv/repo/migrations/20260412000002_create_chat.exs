defmodule Memelex.Repo.Migrations.CreateChat do
  use Ecto.Migration

  def change do
    create table(:chat_channels) do
      add :name,        :string
      add :description, :text
      add :archived,    :boolean, null: false, default: false
      add :created_at,  :string,  null: false
    end

    create table(:chat_channel_members, primary_key: false) do
      add :channel_id, references(:chat_channels, on_delete: :delete_all), null: false
      add :member,     :string, null: false
      add :joined_at,  :string, null: false
    end

    create unique_index(:chat_channel_members, [:channel_id, :member])
    create index(:chat_channel_members, [:member])

    create table(:chat_messages) do
      add :channel_id, references(:chat_channels, on_delete: :delete_all), null: false
      add :sender,     :string, null: false
      add :content,    :text,   null: false
      add :timestamp,  :string, null: false
      add :metadata,   :text,   null: false, default: "{}"
    end

    create index(:chat_messages, [:channel_id, :timestamp])
    create index(:chat_messages, [:sender])
  end
end

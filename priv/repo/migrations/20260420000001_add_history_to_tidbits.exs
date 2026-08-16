defmodule Memelex.Repo.Migrations.AddHistoryToTidbits do
  use Ecto.Migration

  def change do
    alter table(:tidbits) do
      add :history, :text, null: false, default: "[]"
    end
  end
end

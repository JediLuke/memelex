defmodule Memelex.Repo.Migrations.AddStatusToTidbits do
  @moduledoc """
  `TidBit.status` has been a top-level struct field since before the SQLite
  backend existed, and `Memelex.My.TODOs` filters on it, but the original
  `create_tidbits` migration hand-listed the columns and left it out (the same
  slip `history` had, fixed in 20260420000001). Until now every TidBit came
  back with `status: nil` and `set_status/2` was a silent no-op across reload.

  Adds the column and backfills it from a legacy `meta["status"]` where one
  holds a canonical value. Values outside the canonical vocabulary (e.g.
  "pending") are left NULL, which means "untriaged".
  """
  use Ecto.Migration

  @canonical ~w(in_progress blocked done cancelled)

  def up do
    alter table(:tidbits) do
      add :status, :string
    end

    create index(:tidbits, [:status], where: "deleted = 0")

    statuses = Enum.map_join(@canonical, ", ", &"'#{&1}'")

    execute """
    UPDATE tidbits
       SET status = json_extract(meta, '$.status')
     WHERE status IS NULL
       AND json_valid(meta)
       AND json_type(meta) = 'object'
       AND json_extract(meta, '$.status') IN (#{statuses})
    """
  end

  def down do
    drop index(:tidbits, [:status])

    alter table(:tidbits) do
      remove :status
    end
  end
end

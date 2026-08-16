defmodule Memelex.Repo.Migrations.CreateAgentHistory do
  use Ecto.Migration

  def change do
    create table(:agent_history) do
      add :agent_uuid, references(:tidbits, column: :uuid, type: :string, on_delete: :delete_all),
        null: false
      add :cycle_num,    :integer, null: false
      add :phase,        :string,  null: false
      add :summary,      :text
      add :notes,        :text
      add :input,        :text,    null: false, default: "{}"
      add :output,       :text,    null: false, default: "{}"
      add :steps,        :text,    null: false, default: "[]"
      add :step_timings, :text,    null: false, default: "{}"
      add :run_id,       :string
      add :timestamp,    :string,  null: false
    end

    create index(:agent_history, [:agent_uuid, :timestamp])
    create index(:agent_history, [:agent_uuid, :cycle_num])
    create index(:agent_history, [:run_id], where: "run_id IS NOT NULL")
  end
end

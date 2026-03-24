defmodule Memelex.My.Projects do
  alias Memelex.WikiServer
  alias Memelex.Lib.Structs.MemexConcepts.V01.Project
  alias Memelex.Lib.Structs.MemexConcepts.V02.Project, as: ProjectV2

  # ── V01 API (unchanged for backwards compat) ────────────────────

  def new(%Project{} = project) do
    Memelex.My.Wiki.new(%{
      title: "Project: #{project.name}",
      data: project,
      tags: ["my_projects"],
      type: {:struct, Project}
    })
  end

  def new(name) when is_bitstring(name) do
    %Project{} = proj = Project.new(%{"name" => name})
    new(proj)
  end

  # ── V02 API ─────────────────────────────────────────────────────

  def new_v2(%ProjectV2{} = project) do
    Memelex.My.Wiki.new(%{
      title: "Project: #{project.name}",
      data: project,
      tags: ["my_projects", "project_v2"],
      type: {:struct, ProjectV2}
    })
  end

  def new_v2(params) when is_map(params) do
    %ProjectV2{} = proj = ProjectV2.new(params)
    new_v2(proj)
  end

  # ── Shared API ──────────────────────────────────────────────────

  def all do
    {:ok, wiki} = GenServer.call(WikiServer, :list_all_tidbits)
    wiki |> Enum.filter(fn tidbit -> "my_projects" in (tidbit.tags || []) end)
  end

  def list do
    all() |> Enum.map(& &1.title)
  end

  def get(uuid) when is_binary(uuid) do
    Memelex.My.Wiki.get(uuid)
  end

  def update(uuid, changes) when is_binary(uuid) and is_map(changes) do
    with {:ok, tidbit} <- get(uuid) do
      project = tidbit.data
      updated = struct(project, changes)
      updated = if Map.has_key?(updated, :updated_at) do
        %{updated | updated_at: DateTime.utc_now() |> DateTime.to_iso8601()}
      else
        updated
      end
      Memelex.My.Wiki.update(tidbit, %{data: updated})
    end
  end

  def active do
    all() |> Enum.filter(fn t ->
      is_map(t.data) and Map.get(t.data, :status) == :active
    end)
  end

  # ── Pipeline API (lightweight, no task resolution) ──────────────

  def summary(uuid) when is_binary(uuid) do
    with {:ok, tidbit} <- get(uuid) do
      p = tidbit.data
      {:ok, %{
        uuid: tidbit.uuid,
        name: p.name,
        status: p.status,
        health: Map.get(p, :health, :on_track),
        priority: Map.get(p, :priority, :normal),
        budget: Map.get(p, :budget),
        cycles_consumed: Map.get(p, :cycles_consumed, 0),
        lead: Map.get(p, :lead),
        done_when: Map.get(p, :done_when, []),
        not_doing: Map.get(p, :not_doing, []),
        task_count: length(Map.get(p, :tasks, [])),
        recent_decisions: Enum.take(Map.get(p, :decisions, []), -3)
      }}
    end
  end

  # ── GUI API (resolves tasks for kanban rendering) ───────────────

  def for_kanban(uuid) when is_binary(uuid) do
    with {:ok, tidbit} <- get(uuid) do
      project = tidbit.data
      task_uuids = Map.get(project, :tasks, [])
      task_tidbits = resolve_tasks(task_uuids)
      tasks_by_status = group_tasks_by_status(task_tidbits)

      {:ok, %{
        project: project,
        uuid: tidbit.uuid,
        tasks_by_status: tasks_by_status,
        total: length(task_tidbits),
        completed: length(tasks_by_status["completed"] || []),
        pending: length(tasks_by_status["pending"] || []),
        failed: length(tasks_by_status["failed"] || [])
      }}
    end
  end

  # ── Private ─────────────────────────────────────────────────────

  defp resolve_tasks(uuids) do
    Enum.flat_map(uuids, fn uuid ->
      case Memelex.My.Wiki.get(uuid) do
        {:ok, t} -> [t]
        _ -> []
      end
    end)
  end

  defp group_tasks_by_status(task_tidbits) do
    Enum.group_by(task_tidbits, fn t ->
      status_tag = Enum.find(t.tags || [], &String.starts_with?(&1, "status_"))
      if status_tag, do: String.replace_prefix(status_tag, "status_", ""), else: "pending"
    end)
  end
end

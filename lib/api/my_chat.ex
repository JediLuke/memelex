defmodule Memelex.My.Chat do
  @moduledoc """
  Chat operations backed by the SQLite tables. Unified model:
  every conversation is a channel, DMs are just channels with 2 members.

  Senders use a `kind:id` string convention:
    - "owner"             — the human
    - "agent:<tag>"       — an agent
    - "system"            — automated events
    - "external:<...>"    — future external integrations
  """

  import Ecto.Query
  alias Memelex.Repo
  alias Memelex.Schemas.{ChatChannel, ChatChannelMember, ChatMessage}

  # ── Channels ───────────────────────────────────────────────────────────

  @doc """
  Find or create a DM channel between the given members.
  Members is a list of sender strings like `["owner", "agent:moneypenny"]`.
  Returns the channel id.
  """
  def find_or_create_dm(members) when is_list(members) do
    sorted = Enum.sort(members)

    case find_dm_channel(sorted) do
      {:ok, id} -> {:ok, id}
      :not_found -> create_dm(sorted)
    end
  end

  defp find_dm_channel(members) do
    # Find channels where ALL and ONLY these members are present
    member_count = length(members)

    query = from(c in ChatChannel,
      join: m in ChatChannelMember, on: m.channel_id == c.id,
      where: m.member in ^members,
      group_by: c.id,
      having: count(m.member) == ^member_count
    )

    candidates = Repo.all(query)

    # Verify each candidate has exactly these members (no extras)
    match = Enum.find(candidates, fn channel ->
      actual = from(m in ChatChannelMember,
        where: m.channel_id == ^channel.id,
        select: m.member
      ) |> Repo.all() |> Enum.sort()

      actual == members
    end)

    if match, do: {:ok, match.id}, else: :not_found
  end

  defp create_dm(members) do
    now = now_iso8601()

    Repo.transaction(fn ->
      {:ok, channel} =
        %ChatChannel{name: nil, created_at: now, archived: false}
        |> Repo.insert()

      rows = Enum.map(members, fn m ->
        %{channel_id: channel.id, member: m, joined_at: now}
      end)

      Repo.insert_all(ChatChannelMember, rows)
      channel.id
    end)
  end

  @doc "Create a named channel (not a DM)."
  def create_channel(name, members, opts \\ []) do
    description = Keyword.get(opts, :description)
    now = now_iso8601()

    Repo.transaction(fn ->
      {:ok, channel} =
        %ChatChannel{name: name, description: description, created_at: now, archived: false}
        |> Repo.insert()

      rows = Enum.map(members, fn m ->
        %{channel_id: channel.id, member: m, joined_at: now}
      end)

      Repo.insert_all(ChatChannelMember, rows)
      channel.id
    end)
  end

  @doc "List all channels a given member belongs to."
  def channels_for(member) when is_binary(member) do
    from(c in ChatChannel,
      join: m in ChatChannelMember, on: m.channel_id == c.id,
      where: m.member == ^member and c.archived == false,
      order_by: [desc: c.created_at]
    )
    |> Repo.all()
  end

  @doc "List members of a channel."
  def members_of(channel_id) when is_integer(channel_id) do
    from(m in ChatChannelMember, where: m.channel_id == ^channel_id, select: m.member)
    |> Repo.all()
  end

  # ── Messages ───────────────────────────────────────────────────────────

  @doc """
  Post a message to a channel.

  ## Options
    - `:timestamp` — override the timestamp (defaults to now)
    - `:metadata`  — map, stored as JSON
  """
  def post(channel_id, sender, content, opts \\ []) when is_integer(channel_id) do
    timestamp = Keyword.get(opts, :timestamp) || now_iso8601()
    metadata = Keyword.get(opts, :metadata, %{}) |> Jason.encode!()

    %ChatMessage{
      channel_id: channel_id,
      sender: sender,
      content: content,
      timestamp: timestamp,
      metadata: metadata
    }
    |> Repo.insert()
  end

  @doc """
  Fetch messages in a channel. Ordered chronologically (oldest first).

  ## Options
    - `:after_id` — only messages with id > this value
    - `:limit`    — max messages to return (default 100)
  """
  def messages(channel_id, opts \\ []) when is_integer(channel_id) do
    after_id = Keyword.get(opts, :after_id, 0)
    limit = Keyword.get(opts, :limit, 100)

    from(m in ChatMessage,
      where: m.channel_id == ^channel_id and m.id > ^after_id,
      order_by: [asc: m.timestamp, asc: m.id],
      limit: ^limit
    )
    |> Repo.all()
    |> Enum.map(&message_to_map/1)
  end

  @doc """
  Find all unprocessed messages for a given member across all their channels.
  `last_processed` is a map of `channel_id => last_processed_message_id`.
  Returns a list of {channel_id, messages}.
  """
  def unprocessed_for(member, last_processed \\ %{}) when is_binary(member) do
    channels = channels_for(member)

    Enum.map(channels, fn channel ->
      last_id = Map.get(last_processed, channel.id, 0)
      msgs = messages(channel.id, after_id: last_id)
      # Exclude messages sent by this member themselves — they don't "process" their own
      msgs = Enum.reject(msgs, fn m -> m.sender == member end)
      {channel.id, msgs}
    end)
    |> Enum.reject(fn {_id, msgs} -> msgs == [] end)
  end

  defp message_to_map(%ChatMessage{} = m) do
    %{
      id: m.id,
      channel_id: m.channel_id,
      sender: m.sender,
      content: m.content,
      timestamp: m.timestamp,
      metadata: Jason.decode!(m.metadata)
    }
  end

  defp now_iso8601, do: DateTime.utc_now() |> DateTime.to_iso8601()
end

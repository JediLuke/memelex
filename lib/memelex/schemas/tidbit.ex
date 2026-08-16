defmodule Memelex.Schemas.Tidbit do
  @moduledoc "Ecto schema for the tidbits table. Internal — callers use %Memelex.TidBit{}."
  use Ecto.Schema

  @primary_key {:uuid, :string, autogenerate: false}
  schema "tidbits" do
    field :title,      :string
    field :type,       :string
    field :data,       :string, default: "{}"
    field :meta,       :string, default: "{}"
    field :history,    :string, default: "[]"
    field :status,     :string
    field :created,    :string
    field :modified,   :string
    field :creator,    :string
    field :modifier,   :string
    field :deleted,    :boolean, default: false
    field :deleted_at, :string
  end
end

defmodule Memelex.Schemas.Tag do
  use Ecto.Schema
  @primary_key false
  schema "tags" do
    field :tidbit_uuid, :string
    field :tag, :string
  end
end

defmodule Memelex.Schemas.Link do
  use Ecto.Schema
  @primary_key false
  schema "links" do
    field :from_uuid, :string
    field :to_uuid,   :string
    field :kind,      :string
    field :created,   :string
  end
end

defmodule Memelex.Schemas.ChatChannel do
  use Ecto.Schema
  schema "chat_channels" do
    field :name,        :string
    field :description, :string
    field :archived,    :boolean, default: false
    field :created_at,  :string
  end
end

defmodule Memelex.Schemas.ChatChannelMember do
  use Ecto.Schema
  @primary_key false
  schema "chat_channel_members" do
    field :channel_id, :integer
    field :member,     :string
    field :joined_at,  :string
  end
end

defmodule Memelex.Schemas.ChatMessage do
  use Ecto.Schema
  schema "chat_messages" do
    field :channel_id, :integer
    field :sender,     :string
    field :content,    :string
    field :timestamp,  :string
    field :metadata,   :string, default: "{}"
  end
end

defmodule Memelex.Schemas.AgentHistory do
  use Ecto.Schema
  schema "agent_history" do
    field :agent_uuid,   :string
    field :cycle_num,    :integer
    field :phase,        :string
    field :summary,      :string
    field :notes,        :string
    field :input,        :string, default: "{}"
    field :output,       :string, default: "{}"
    field :steps,        :string, default: "[]"
    field :step_timings, :string, default: "{}"
    field :run_id,       :string
    field :timestamp,    :string
  end
end

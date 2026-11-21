defmodule Memelex.TidBit do
  @moduledoc """
  modelled after the `tiddler` of TiddlyWiki.

  https://tiddlywiki.com/#TiddlerFields

  This module is really only supposed to contain the struct
  definition for TidBits. However, on the command-line, it
  it convenient/untuitive sometimes to think of things from
  a TidBit-centric perspective, e.g. `TidBit.new()` to make
  a new TidBit, so there are some functions declared here
  purely as API-sugar.
  """

  @enforce_keys [:uuid, :title, :created, :creator, :modified, :modifier]

  @derive Jason.Encoder
  alias Memelex.Lib.Structs.MemexConcepts.V01.Collection
  require Logger
  use StructAccess

  alias Memelex.Lib.Structs.MemexConcepts.V01.Agent

  defstruct [
    # each tiddler has a UUID
    uuid: nil,
    # the unique name for this tidbit
    title: nil,
    # the body of the tidbit
    data: nil,
    # The time this tidbit was last modified
    modified: nil,
    # The name of the last person to modify this TidBit
    modifier: nil,
    # the date this tidbit was created
    created: nil,
    # the name of the person who created ths TidBit
    creator: nil,
    # the type of a tidbit - could be a "text" for normal text tidbit, or point to an external text snippet, or be a Struct...
    type: [],
    # a list of tags associated with a TidBit
    tags: [],
    # a list of all the linked TidBits, as `%{uuid, title, kind, created}` -
    # `kind` says what the link means: "mentions" for a memex:// link in the
    # body (see `Memelex.Utils.LinkSync`), e.g. "subtask_of" for a structural
    # one, "" when untyped
    links: [],
    # a list of all the Tidbits which link to this one, same shape; read-only,
    # derived from the other tidbits' links when this one is loaded
    backlinks: [],
    # an internal flag - we can "archive" TidBits this way
    status: nil,
    # each time a TidBit changes, we track the history #TODO
    history: [],
    # a flag that we set to true when need to create a TidBit but which hasn't been saved to disk yet
    # draft?: true,
    # a flag for allowing soft-delete
    deleted?: false,
    # timestamp for deletion, if it has been soft-deleted
    deleted_at: nil,
    # the text to be displayed in a tab or button
    # caption: nil,
    # a place to put extra data, e.g. `due_date`
    meta: []
  ]

  # NOTE the ONLY place this should get called from is Memelex.My.Wiki, all other parts of the softwre wanting to interface with the Wiki need to go through that module
  def new(params) do
    Memelex.Utils.TidBits.ConstructorLogic.construct(params)

    #TODO save it here??
  end

  # def new(params, save?: true) do
  #   params
  #   |> new()
  #   |> Memelex.My.Wiki.save()
  # end

  @doc ~s(This is here for the sake of the nice API: TidBit.new/1)
  # def new(params) do
  #   Memelex.My.Wiki.new(params)
  # end

  # @doc ~s(This is here for the sake of the nice API: TidBit.update/2)
  # def update(tidbit, params) do
  #   Memelex.My.Wiki.update(tidbit, params)
  # end

  # def list do
  #   Memelex.My.Wiki.list()
  # end

  # def find(search_term) do
  #   Memelex.My.Wiki.find(search_term)
  # end

  # def find(exact: search_term) do
  #   Memelex.My.Wiki.find(exact: search_term)
  # end

  def open(%{type: ["external" | _rest]} = tidbit) do
    Memelex.Utils.ToolBag.open_external_textfile(tidbit)
  end

  def link(base_node, link_node, kind \\ "") do
    Memelex.My.Wiki.link(base_node, link_node, kind)
  end

  # def tag(tidbit, tag) do
  #   add_tag(tidbit, tag)
  # end

  # def add_tag(tidbit, tag) do
  #   Memelex.My.Wiki.add_tag(tidbit, tag)
  # end

  @doc ~s(When we need to reference a TidBit e.g. a list of TidBits, use this function to get the reference.)
  def construct_reference(%{title: t, uuid: uuid}) do
    %{title: t, uuid: uuid}
  end

  @doc ~s(This is the string format used to reference TidBits inside other TidBits.)
  def construct_link_string(%{title: t, uuid: uuid}) do
    "[#{t}](memex://#{uuid})"
  end

  @doc """
  Apply a modification to a %TidBit{} struct & return the updated struct.

  This function does NOT save the TidBit in the Memexex permanent memory!
  It *only* casts from one struct to another based on a known modification.
  """

  # def modify(
  #   %__MODULE__{gui: %{mode: :edit}} = tidbit,
  #   {:backspace, 1 = x, :at_cursor}
  # ) when is_integer(x) and x >= 1 do

  #   # figure out if we're backspacing the title or the body (which is saved as `data` on a TidBit struct)
  #   focus = tidbit.gui.focus
  #   tidbit_field = case focus do
  #     :title -> :title
  #     :body  -> :data #TODO just call it body, this was a bad idea
  #   end

  #   text_2_backspace = Map.get(tidbit, tidbit_field)
  #   cursor_2_move = Map.get(tidbit.gui.cursors, focus)

  #   {new_data, new_cursor} =
  #     QuillEx.Tools.TextEdit.backspace(text_2_backspace, cursor_2_move, x, :at_cursor)

  #   put_in(tidbit.gui.cursors[focus], new_cursor)
  #   |> Map.put(tidbit_field, new_data)
  # end

  # def modify(%__MODULE__{gui: %{mode: _old_mode}} = tidbit, {:gui, :mode, new_gui_mode}) when new_gui_mode in [:edit, :normal] do
  #   put_in(tidbit.gui.mode, new_gui_mode)
  # end

  # def modify(
  #     %__MODULE__{gui: %{mode: :edit}} = tidbit,
  #     {:insert_text, txt, :at_cursor}) when is_bitstring(txt)
  # do

  #   focus = tidbit.gui.focus
  #   tidbit_field = case focus do
  #     :title -> :title
  #     :body  -> :data #TODO just call it body, this was a bad idea
  #   end

  #   current_text = Map.get(tidbit, tidbit_field)
  #   current_crsr = Map.get(tidbit.gui.cursors, focus)

  #   {new_text, new_cursor} =
  #     QuillEx.Tools.TextEdit.insert_text_at_cursor(%{
  #           old_text: current_text,
  #           cursor: current_crsr,
  #           text_2_insert: txt
  #       })

  #   put_in(tidbit.gui.cursors[focus], new_cursor)
  #   |> Map.put(tidbit_field, new_text)
  # end

  # def modify(
  #   %__MODULE__{gui: %{mode: :edit, focus: :title}} = tidbit,
  #   {:move_cursor, _section, {_delta_line, _delta_col} = delta}
  # ) do
  #   new_cursor = QuillEx.Tools.TextEdit.move_cursor(
  #       tidbit.title,
  #       tidbit.gui.cursors.title,
  #       delta
  #     )

  #   put_in(tidbit.gui.cursors.title, new_cursor)
  # end

  # def modify(
  #   %__MODULE__{gui: %{focus: :body}, type: ["external", "textfile"]} = tidbit,
  #   {:move_cursor, _section, _delta}
  # ) do
  #   Logger.warning "unable to apply modification: `:move_cursor` to tidbit of type: #{inspect tidbit.type}"
  #   tidbit
  # end

  # def modify(
  #   %__MODULE__{gui: %{mode: :edit}} = tidbit,
  #   {:move_cursor, section, {_d_line, _d_col} = delta})
  # do

  #   tidbit_field = case section do
  #     :title -> :title
  #     :body  -> :data #TODO just call it body, this was a bad idea
  #   end

  #   current_text = Map.get(tidbit, tidbit_field)
  #   current_crsr = Map.get(tidbit.gui.cursors, section)

  #   new_cursor = QuillEx.Tools.TextEdit.move_cursor(current_text, current_crsr, delta)

  #   put_in(tidbit.gui.cursors[section], new_cursor)
  # end

  # def modify(%__MODULE__{} = tidbit, {:set_gui_mode, new_mode = :edit, focus: new_focus}) do
  #   new_tidbit_gui =
  #     tidbit.gui |> Map.merge(%{
  #       mode: new_mode,
  #       focus: new_focus,
  #       # stash the current saved contents, incase we discard these edits
  #       stash: %{
  #           title: tidbit.title,
  #           body: tidbit.data
  #       }
  #     })

  #   put_in(tidbit.gui, new_tidbit_gui)
  # end

  # def modify(%__MODULE__{gui: %{mode: :edit}} = tidbit, focus: new_focus) when new_focus in [:title, :body] do
  #   put_in(tidbit.gui.focus, new_focus)
  # end

  # def update([%Memelex.TidBit{type: ["text"], data: body} = tidbit], _updates = %{append: note})
  #     when is_bitstring(body) and is_bitstring(note) do
  #   now =
  #     Memelex.My.current_time()
  #     |> Memelex.Utils.StringifyDateTimes.format("XXmonYY-HH:mm")

  #   new_body = body <> ~s|\n
  #     \n
  #     Addendum ~ #{now} : #{note}
  #     |

  #   new_tidbit = %{tidbit | data: new_body}
  #   save(new_tidbit)
  # end

  def modify(%__MODULE__{} = tidbit, %{title: new_title}) when is_binary(new_title) do
    %{tidbit | title: new_title}
  end

  def modify(%__MODULE__{} = tidbit, %{tag: new_tag}) when is_binary(new_tag) do
    modify(tidbit, %{add_tags: [new_tag]})
  end

  def modify(%__MODULE__{} = tidbit, %{add_tags: new_tags}) when is_list(new_tags) do
    valid_tags = validate_tags(new_tags)
    %{tidbit | tags: tidbit.tags ++ valid_tags}
  end

  def modify(%__MODULE__{} = tidbit, %{replace_tags: new_tags}) when is_list(new_tags) do
    valid_new_tags = validate_tags(new_tags)
    %{tidbit | tags: valid_new_tags}
  end

  def modify(%__MODULE__{} = tidbit, %{remove_tags: tags_to_remove}) when is_list(tags_to_remove) do
    drop_set = MapSet.new(tags_to_remove)
    new_tags = (tidbit.tags || []) |> Enum.reject(&MapSet.member?(drop_set, &1))
    %{tidbit | tags: new_tags}
  end

  def modify(%__MODULE__{} = tidbit, {:add_meta, new_meta}) when is_map(new_meta) do
    %{tidbit | meta: tidbit.meta ++ [new_meta]}
  end

  def modify(%__MODULE__{meta: meta_list} = tidbit, %{merge_meta: new_meta}) when is_map(new_meta) do
    current = case meta_list do
      [m | _] when is_map(m) -> m
      _ -> %{}
    end
    %{tidbit | meta: [Map.merge(current, new_meta)]}
  end

  def modify(%__MODULE__{type: ["text"]} = tidbit, %{data: new_data}) when is_binary(new_data) do
    %{tidbit | data: new_data}
  end

  def modify(
        %__MODULE__{type: ["struct", struct_mod]} = tidbit,
        %{data: new_data}
      )
      when is_atom(struct_mod) do
    if new_data.__struct__ != struct_mod do
      raise "Struct-type TidBits can only contain a struct of that type in the `data` field. #{inspect(%{struct_type: struct_mod, bad_data: new_data})}"
    end

    %{tidbit | data: new_data}
  end

  def modify(%__MODULE__{meta: old_meta} = tidbit, %{meta: new_meta}) when is_map(old_meta) and is_map(new_meta) do
    %{tidbit | meta: Map.merge(old_meta, new_meta)}
  end

  # def modify(%__MODULE__{meta: []} = tidbit, %{meta: new_meta}) when is_map(new_meta) do
  #   %{tidbit | meta: [new_meta]}
  # end

  @actions "actions"

  # a specific modification of the meta of #TODOs
  def modify(%__MODULE__{tags: tags, meta: meta} = tidbit, %{add_action: a}) when is_binary(a) do
    if not Enum.member?(tags, "#TODO") do
      raise "Can not modify the priority of a TidBit which is not a #TODO."
    end

    case meta do
      [] ->
        # %{tidbit | meta: [%{"urgency" => 1, "importance" => 1}]}
        %{tidbit | meta: [%{@actions => [a]}]}

      [%{@actions => a_list} = t_meta_map] ->
        # probably we want to overwrite here, or put the old/new one in as the next in a list of actions or something
        # raise "We already have a next action for this TidBit."

        # by convention for #TODOs `meta` is a list containing one map
        %{tidbit | meta: [t_meta_map |> Map.merge(%{@actions => a_list ++ [a]})]}

      [t_meta_map] when is_map(t_meta_map) ->
        # the TidBit has a meta field, but it's not a map with a priority key
        %{tidbit | meta: [Map.merge(t_meta_map, %{@actions => [a]})]}
    end
  end

  def modify(%__MODULE__{} = tidbit, %{append_to_history: log_msg}) when is_binary(log_msg) do
    # we shouldn't ever have a nil history, but some very old memexes
    # might have tidbits with a nil history, so just in case...
    # ["#{DateTime.utc_now()}: #{log_msg}"]
    new_history =
      (tidbit.history || []) ++
        [%{timestamp: DateTime.utc_now(), log: log_msg}]

    %{tidbit | history: new_history}
  end

  def modify(%__MODULE__{} = tidbit, %{append_history_entry: entry}) when is_map(entry) do
    stamped = Map.put_new_lazy(entry, :timestamp, fn -> DateTime.utc_now() end)
    %{tidbit | history: (tidbit.history || []) ++ [stamped]}
  end

  # Full-data update for agent tidbits — used by save_state/1 to persist the entire Agent struct
  def modify(%__MODULE__{data: %Agent{}} = tidbit, %{data: %Agent{} = new_agent}) do
    %{tidbit | data: new_agent}
  end

  def modify(%__MODULE__{data: %Agent{} = agent} = tidbit, %{agent_status: agent_s}) do
    new_agent = %{agent|status: agent_s}
    %{tidbit|data: new_agent}
  end

  def modify(%__MODULE__{data: %Agent{} = agent} = tidbit, %{agent_run_policy: new_policy}) when is_map(new_policy) do
    new_agent = %{agent | run_policy: new_policy}
    %{tidbit | data: new_agent}
  end

  def modify(%__MODULE__{data: %Agent{} = agent} = tidbit, %{agent_config: new_config}) when is_map(new_config) do
    merged = Map.merge(agent.config || %{}, new_config)
    %{tidbit | data: %{agent | config: merged}}
  end

  def modify(%__MODULE__{} = tidbit, %{links: new_links}) when is_list(new_links) do
    %{tidbit | links: new_links}
  end

  def modify(%__MODULE__{} = tidbit, %{backlinks: new_backlinks}) when is_list(new_backlinks) do
    %{tidbit | backlinks: new_backlinks}
  end

  # TODO probably dont keep this one but just to get the ball rolling on a new feature...
  # def modify(%__MODULE__{tags: tags, meta: meta} = tidbit, %{next_action: a}) do
  #   if not Enum.member?(tags, "#TODO") do
  #     raise "Can not modify the priority of a TidBit which is not a #TODO."
  #   end

  #   case meta do
  #     [] ->
  #       # %{tidbit | meta: [%{"urgency" => 1, "importance" => 1}]}
  #       %{tidbit | meta: [%{"next_action" => a}]}

  #     [%{"next_action" => na} = t_meta] when is_binary(na) ->
  #       # probably we want to overwrite here, or put the old/new one in as the next in a list of actions or something
  #       raise "We already have a next action for this TidBit."

  #     # %{tidbit | meta: [Map.merge(t_meta, %{"priority" => p + 1})]}

  #     [t_meta] when is_map(t_meta) ->
  #       # the TidBit has a meta field, but it's not a map with a priority key
  #       %{tidbit | meta: [Map.merge(t_meta, %{"next_action" => a})]}
  #   end
  # end

  # Canonical TODO status vocabulary. Kept in sync with the guards in
  # `Memelex.My.TODOs` (guards cannot call remote functions). `nil` means
  # untriaged. Persisted in the `tidbits.status` column since migration
  # 20260816000001.
  @todo_statuses ["in_progress", "blocked", "done", "cancelled"]
  def todo_statuses, do: @todo_statuses

  def modify(%__MODULE__{} = tidbit, %{"status" => s}) when s in @todo_statuses or is_nil(s) do
    %{tidbit | status: s}
  end

  def modify(
        %__MODULE__{} = tidbit,
        %{
          "planned_date" => %Date{} = pd
        } = planned_date
      ) do
    if not Enum.member?(tidbit.tags, "#TODO") do
      raise "Can not modify the priority of a TidBit which is not a #TODO."
    end

    case tidbit.meta do
      [] ->
        # new_history =
        #   (tidbit.history || []) ++
        #     ["#{DateTime.utc_now()}: Setting 'planned_date' to #{inspect(pd)}"]

        %{tidbit | meta: [planned_date]}
        |> add_h_log("Setting 'planned_date' to #{inspect(pd)}")

      [%{"planned_date" => old_pd} = t_meta] ->
        # new_history =
        #   (tidbit.history || []) ++
        #     [
        #       "#{DateTime.utc_now()}: Updating 'planned_date' from #{inspect(old_pd)} to #{inspect(pd)}"
        #     ]

        %{tidbit | meta: [Map.merge(t_meta, planned_date)]}
        |> add_h_log("Updating 'planned_date' from #{inspect(old_pd)} to #{inspect(pd)}")

      [t_meta] when is_map(t_meta) ->
        # the TidBit has a meta field, but it's not a map with a priority key
        # new_history =
        #   (tidbit.history || []) ++
        #     [
        #       "#{DateTime.utc_now()}: Setting 'planned_date' to #{inspect(pd)}"
        #     ]

        %{tidbit | meta: [Map.merge(t_meta, planned_date)]}
        |> add_h_log("Setting 'planned_date' to #{inspect(pd)}")
    end
  end

  def modify(
        %__MODULE__{} = tidbit,
        %{
          "planned_date" => pd = %{"the_week_beginning_on" => %Date{} = _start_of_week}
        } = planned_date
      ) do
    if not Enum.member?(tidbit.tags, "#TODO") do
      raise "Can not modify the priority of a TidBit which is not a #TODO."
    end

    # case tidbit.meta do
    #   [] ->
    #     # %{tidbit | meta: [%{"urgency" => 1, "importance" => 1}]}
    #     %{tidbit | meta: [planned_date]}

    #   [%{"planned_date" => pd} = _t_meta] ->
    #     # probably we want to overwrite here, or put the old/new one in as the next in a list of actions or something
    #     raise "This TODO already has a planned date."

    #   # %{tidbit | meta: [Map.merge(t_meta, %{"priority" => p + 1})]}

    #   [t_meta] when is_map(t_meta) ->
    #     # the TidBit has a meta field, but it's not a map with a priority key
    #     %{tidbit | meta: [Map.merge(t_meta, planned_date)]}
    # end
    case tidbit.meta do
      [] ->
        # new_history =
        #   (tidbit.history || []) ++
        #     ["#{DateTime.utc_now()}: Setting 'planned_date' to #{inspect(pd)}"]

        %{tidbit | meta: [planned_date]}
        |> add_h_log("Setting 'planned_date' to #{inspect(pd)}")

      [%{"planned_date" => old_pd} = t_meta] ->
        # new_history =
        #   (tidbit.history || []) ++
        #     [
        #       "#{DateTime.utc_now()}: Updating 'planned_date' from #{inspect(old_pd)} to #{inspect(pd)}"
        #     ]

        %{tidbit | meta: [Map.merge(t_meta, planned_date)]}
        # %{tidbit | meta: [Map.merge(t_meta, planned_date)], history: new_history}
        |> add_h_log("Updating 'planned_date' from #{inspect(old_pd)} to #{inspect(pd)}")

      [t_meta] when is_map(t_meta) ->
        # the TidBit has a meta field, but it's not a map with a priority key
        # new_history =
        #   (tidbit.history || []) ++
        #     [
        #       "#{DateTime.utc_now()}: Setting 'planned_date' to #{inspect(pd)}"
        #     ]

        # %{tidbit | meta: [Map.merge(t_meta, planned_date)], history: new_history}
        %{tidbit | meta: [Map.merge(t_meta, planned_date)]}
        |> add_h_log("Setting 'planned_date' to #{inspect(pd)}")
    end
  end

  def modify(
        %__MODULE__{} = tidbit,
        %{"due_date" => _d_date} = due_date
      ) do
    if not Enum.member?(tidbit.tags, "#TODO") do
      raise "Can not modify the priority of a TidBit which is not a #TODO."
    end

    # new_meta = Map.get(tidbit, :meta, [])
    # %{tidbit | meta: [Map.merge(t_meta, %{"next_action" => a})]}

    # add_or_overwrite_meta(tidbit, planned_date)
    case tidbit.meta do
      [] ->
        # %{tidbit | meta: [%{"urgency" => 1, "importance" => 1}]}
        %{tidbit | meta: [due_date]}

      [%{"due_date" => _dd} = _t_meta] ->
        # probably we want to overwrite here, or put the old/new one in as the next in a list of actions or something
        raise "This TODO already has a planned date."

      # %{tidbit | meta: [Map.merge(t_meta, %{"priority" => p + 1})]}

      [t_meta] when is_map(t_meta) ->
        # the TidBit has a meta field, but it's not a map with a priority key
        %{tidbit | meta: [Map.merge(t_meta, due_date)]}
    end
  end

  # def add_or_overwrite_meta(%__MODULE__{} = tidbit, new_meta) do
  #   case tidbit.meta do
  #     [] ->
  #       # %{tidbit | meta: [%{"urgency" => 1, "importance" => 1}]}
  #       %{tidbit | meta: [new_meta]}

  #     [%{new_meta_key => _} = _t_meta] ->
  #       # probably we want to overwrite here, or put the old/new one in as the next in a list of actions or something
  #       raise "This TODO already has a planned date."

  #     # %{tidbit | meta: [Map.merge(t_meta, %{"priority" => p + 1})]}

  #     [t_meta] when is_map(t_meta) ->
  #       # the TidBit has a meta field, but it's not a map with a priority key
  #       %{tidbit | meta: [Map.merge(t_meta, new_meta)]}
  #   end
  # end

  def modify(%__MODULE__{tags: t_list, meta: meta} = tidbit, %{"priority" => p}) when is_integer(p) and p >= 1 do
    if not Enum.member?(t_list, "#TODO") do
      raise "Can not modify the priority of a TidBit which is not a #TODO."
    end

    case meta do
      [] ->
        # %{tidbit | meta: [%{"urgency" => 1, "importance" => 1}]}
        %{tidbit | meta: [%{"priority" => p}]}

      # [%{"priority" => p} = t_meta] when is_integer(p) ->
      #   %{tidbit | meta: [Map.merge(t_meta, %{"priority" => p})]}

      [t_meta] when is_map(t_meta) ->
        # the TidBit has a meta field, but it's not a map with a priority key
        %{tidbit | meta: [Map.merge(t_meta, %{"priority" => p})]}
    end
  end

  def modify(%__MODULE__{tags: t_list, meta: meta} = tidbit, %{priority: :higher}) do
    if not Enum.member?(t_list, "#TODO") do
      raise "Can not modify the priority of a TidBit which is not a #TODO."
    end

    case meta do
      [] ->
        # %{tidbit | meta: [%{"urgency" => 1, "importance" => 1}]}
        %{tidbit | meta: [%{"priority" => 1}]}

      [%{"priority" => p} = t_meta] when is_integer(p) and p >= 0 ->
        %{tidbit | meta: [Map.merge(t_meta, %{"priority" => p + 1})]}

      [t_meta] when is_map(t_meta) ->
        # the TidBit has a meta field, but it's not a map with a priority key
        %{tidbit | meta: [Map.merge(t_meta, %{"priority" => 1})]}
    end
  end

  def modify(
        %__MODULE__{type: ["struct", Collection], data: %Collection{items: c_items}} = tidbit,
        %{
          add_item_to_this_collection: %Memelex.TidBit{uuid: t_uuid, title: t_title, type: t_type}
        }
      ) do
    new_items = c_items ++ [%{uuid: t_uuid, title: t_title, type: t_type}]
    %{tidbit | data: %{tidbit.data | items: new_items}}
  end

  def modify(
        %__MODULE__{} = tidbit,
        {:part_of_collection, %Memelex.TidBit{type: ["struct", Collection]} = collection_t}
      ) do
    # new_items = c_items ++ [%{uuid: t_uuid, title: t_title, type: t_type}]
    # %{tidbit | data: %{tidbit.data | items: new_items}}

    # case meta do
    #   [] ->
    #     # %{tidbit | meta: [%{"urgency" => 1, "importance" => 1}]}
    #     %{tidbit | meta: [%{"priority" => 1}]}

    #   [%{"part_of_collections" => p} = t_meta] when is_integer(p) and p >= 0 ->
    #     %{tidbit | meta: [Map.merge(t_meta, %{"priority" => p + 1})]}

    #   [t_meta] when is_map(t_meta) ->
    #     # the TidBit has a meta field, but it's not a map with a priority key
    #     %{tidbit | meta: [Map.merge(t_meta, %{"priority" => 1})]}
    # end


    # %{tidbit | meta: %{tidbit.data | items: new_items}}

    new_meta =
      case m = tidbit.meta do
        # [] ->
        #   # %{tidbit | meta: [%{"urgency" => 1, "importance" => 1}]}
        #   %{tidbit | meta: [%{"priority" => 1}]}

        # [%{"priority" => p} = t_meta] when is_integer(p) and p >= 0 ->
        #   %{tidbit | meta: [Map.merge(t_meta, %{"priority" => p + 1})]}

        # [t_meta] when is_map(t_meta) ->
        #   # the TidBit has a meta field, but it's not a map with a priority key
        #   %{tidbit | meta: [Map.merge(t_meta, %{"priority" => 1})]}

        #TODO maybe change this to "member_of_these_collections
        %{"member_of_these_collections" => collections_list} ->
          Map.merge(m, %{"member_of_these_collections" => collections_list ++ [collection_t.uuid]})

        m when is_map(m) ->
          Map.merge(m, %{"member_of_these_collections" => [collection_t.uuid]})

        # _otherwise ->
        #   raise "couldn't match META"
      end

    %{tidbit | meta: new_meta}
  end

  def due_date(%__MODULE__{} = t) do
    case t do
      %{meta: [%{"due_date" => due_date}]} ->
        _due_date = make_datetype(due_date)

      _otherwise ->
        nil
    end
  end

  def due_date(%__MODULE__{} = tidbit, as: String) do
    case due_date(tidbit) do
      nil ->
        nil

      %Date{} = d ->
        Date.to_string(d)
    end
  end

  def priority(%__MODULE__{} = tidbit) do
    case tidbit do
      %{meta: [%{"priority" => p}]} ->
        p

      _otherwise ->
        nil
    end
  end

  def planned_date(%__MODULE__{} = tidbit) do
    case tidbit do
      %{meta: [%{"planned_date" => %{"the_week_beginning_on" => week_start}}]} ->
        _plnd_date = make_datetype(week_start)

      %{meta: [%{"planned_date" => plnd_date}]} ->
        _plnd_date = make_datetype(plnd_date)

      _otherwise ->
        nil
    end
  end

  def planned_date(%__MODULE__{} = tidbit, as: String) do
    case planned_date(tidbit) do
      nil ->
        nil

      %Date{} = d ->
        Date.to_string(d)
    end
  end

  defp make_datetype(%Date{} = d), do: d

  # TODO this feels like hacking around something that ought not exist!?!? Why are we having different datetime strings in different places??
  defp make_datetype(date) when is_binary(date) do
    case DateTime.from_iso8601(date) do
      {:ok, d_datetime, _offset} ->
        d_datetime

      {:error, _reason} ->
        # Try parsing as a Date
        case Date.from_iso8601(date) do
          {:ok, d_date} ->
            # Convert Date to DateTime for consistency
            # DateTime.new!(parsed_date, ~T[00:00:00], "Etc/UTC")
            d_date

          {:error, _reason} ->
            raise ArgumentError, "Invalid date format when calculating TidBit planned/due date"
        end
    end
  end

  def validate_tags(tags) do
    tags
    |> Enum.filter(&is_binary(&1))
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def add_h_log(%__MODULE__{} = tidbit, log_msg) when is_binary(log_msg) do
    modify(tidbit, %{append_to_history: log_msg})
  end

  #  def modify(tidbit, {:append_to_body, text}) do
  #     body_cursor = tidbit.gui.cursors.body
  #     put_in(tidbit.gui.cursors.body, move_cursor(body_cursor, {:columns_right, String.length(text)}))
  #     |> Map.put(:data, tidbit.data <> text)
  #  end

  #  def modify(tidbit, {:append_to_body, text}) do
  #     body_cursor = tidbit.gui.cursors.body
  #     put_in(tidbit.gui.cursors.body, move_cursor(body_cursor, {:columns_right, String.length(text)}))
  #     |> Map.put(:data, tidbit.data <> text)
  #  end

  #  def modify(tidbit, {:insert_text, t, in: :body, at: {:cursor, c}}) do
  #     {new_data, new_cursor} =
  #        QuillEx.Tools.TextEdit.insert_text_at_cursor(%{
  #           old_text: tidbit.data,
  #           cursor: c,
  #           text_2_insert: t
  #        })

  #     put_in(tidbit.gui.cursors.body, new_cursor)
  #     |> Map.put(:data, new_data)
  #  end

  # def modify(tidbit, [move_cursor: {:body, delta}]) do
  #    current_cursor = tidbit.gui.cursors.body

  #    new_cursor = QuillEx.Tools.TextEdit.move_cursor(tidbit.data, current_cursor, delta)

  #    put_in(tidbit.gui.cursors.body, new_cursor)
  # end
end

# defmodule Flamelex.Structs.TidBit do
#   @moduledoc false
#   require Logger

#   defguard is_valid(data) when is_map(data)

#   @derive Jason.Encoder
#   defstruct [
#     uuid: nil,                # a UUIDv4
#     hash: nil,                # the md5 of the tidbit
#     title: nil,               # Title of the TidBit
#     tags: [],                 # any tags we want to apply to this TidBit
#     creation_timestamp: nil,  # when the TidBit was created
#     content: nil,             # actual TidBit content
#     remind_me_datetime: nil,  # when to remind me (for reminder TidBits)
#     due_datetime: nil,        # the due date (for reminders)
#     log: nil                  # a log of edits for this TidBit
#   ]

#   def initialize(data), do: validate(data) |> create_struct()

#   def ack_reminder(reminder = %__MODULE__{tags: old_tags}) when is_list(old_tags) do
#     new_tags =
#       old_tags
#       |> Enum.reject(& &1 == "reminder")
#       |> Enum.concat(["ackd_reminder"])

#     reminder |> Map.replace!(:tags, new_tags)
#   end

#   ## private functions
#   ## -------------------------------------------------------------------

#   defp validate(%{title: t, tags: tags, content: c} = data)
#     when is_binary(t) and is_list(tags) and is_binary(c) do
#       data = data |> Map.merge(%{
#         uuid: UUID.uuid4(),
#         creation_timestamp: DateTime.utc_now()
#       })

#       # take a hash of all other elements in the map
#       hash =
#         :crypto.hash(:md5, data |> Jason.encode!())
#         |> Base.encode16()
#         |> String.downcase()
#       data |> Map.merge(%{hash: hash}) #TODO test this hashing thing
#   end
#   defp validate(_else), do: :invalid_data

#   defp create_struct(:invalid_data), do: raise "Invalid data provided when initializing #{__MODULE__}."
#   defp create_struct(data), do: struct(__MODULE__, data)

# end

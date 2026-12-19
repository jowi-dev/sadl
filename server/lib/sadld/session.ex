defmodule Sadld.Session do
  @moduledoc """
  One conversation. Each session is a process under
  `Sadld.SessionSupervisor`, registered in `Sadld.SessionRegistry` by an id
  minted at `start/1`, so a crash in one session leaves the others alone.

  The session owns the message list and runs turns. A turn sends the
  conversation to the provider, streams the reply text, runs any tool calls
  and feeds their results back, repeating until a reply has no tool calls.
  The loop runs in a task under `Sadld.TurnSupervisor` so the session keeps
  answering calls, and `cancel/1` can kill it mid-turn.

  Progress is broadcast on the session's `Sadld.SessionEvents` topic, so
  every subscriber receives
  `{:session_event, session_id, %Sadld.Protocol.Notification{}}` messages:
  the `turn.delta`, `tool.call`, `permission.request`, `tool.result`,
  `turn.compacted`, `turn.end` and `error` notifications of
  `docs/protocol.md`, in order. All of them are sent by the session
  process, so a subscriber that also made the `send_message/2` call gets the
  reply before the turn's first notification. `request_exit/1` broadcasts
  `app.exit` the same way.

  Each tool call is checked against the session's `Sadld.Permissions`
  policy before it runs. A denied call fails with an error result the model
  reads. A call the policy asks about is broadcast as `permission.request`
  and waits, with the rest of the turn, until `permit/3` answers it or the
  turn is cancelled.

  Before each request to the provider, a turn checks whether the context
  is near the model's limit and, if so, compacts it with
  `Sadld.Compaction` first. `compact/1` does the same on demand. A
  compaction changes only what is sent: the message list and the store keep
  every message, and the latest compaction is stored beside them and
  reloaded when the session starts. The context's size is the provider's
  reported usage for the last request plus an estimate of the messages
  since, or an estimate of the whole context when there is no report yet.

  A turn appends to the message list only at consistent points: the user
  message when it starts, then each assistant reply together with the
  results of its tool calls. A cancelled or failed turn keeps the steps it
  finished.

  Every append is written to `Sadld.Store` first, and the user message is
  stored before `send_message/2` replies. A session process rebuilds its
  message list from the store when it starts, so one the supervisor
  restarts after a crash, or one brought back by `resume/2`, carries on
  where it left off. A turn that was running when the process died is lost.

  A session's `Sadld.Plugin`s extend it (ADR-0004). Their tools are offered
  to the model after the session's own, and calls to them run in the
  plugin. From the turn task, the session passes the system prompt through
  them before each model call, a slash command's expanded template before
  it becomes the prompt (`command/4`), the prompt when a turn starts (text
  they add follows it as user messages of its own), and each tool result
  before the model reads it. A compaction runs their compaction hooks
  around its summary request (see `Sadld.Plugin`). They hear
  `session.created` when a new session starts, `session.status` busy and
  idle around each turn, `session.idle` after it, `session.error` when it
  fails, `session.compacted` after a compaction and `session.deleted` when
  `delete/1` removes it.

  A top-level session also offers the model `Sadld.Subagent`'s `task` tool,
  after its own tools, which runs a prompt in a child session.

  A child session, started by `create_child/1`, runs under a parent: it
  inherits the parent's cwd, model, provider, tools, permission policy,
  system prompt and plugins, and is stored with the parent's id. Children
  are left out of `list/0`, and a child's tool call that its policy would
  ask about is denied instead, since no client watches a child. `prompt/3`
  runs a turn and waits for its reply, which is how a parent, or a plugin,
  puts a child to work.
  """

  use GenServer, restart: :transient

  alias Sadld.Protocol.Notification
  alias Sadld.{Commands, Compaction, Permissions, Plugin, SessionEvents, Store, Subagent}

  @registry Sadld.SessionRegistry
  @supervisor Sadld.SessionSupervisor
  @task_supervisor Sadld.TurnSupervisor

  # JSON-RPC "Internal error" (docs/protocol.md), for failures mid-turn.
  @internal_error -32_603

  @zero_usage %{input_tokens: 0, output_tokens: 0}

  @type id :: String.t()

  @type info :: %{id: id(), cwd: Path.t(), model: String.t(), updated_at: DateTime.t()}

  @doc """
  Records a new session in `Sadld.Store`, starts it under
  `Sadld.SessionSupervisor` and returns its id.

  Options:

    * `:cwd` (required) - directory the session's tools run in
    * `:model` (required) - model name, passed to the provider as `:model`
    * `:provider` (required) - `{module, opts}` for a `Sadld.Provider`
    * `:tools` (required) - `{module, opts}` for a `Sadld.ToolRunner`
    * `:permissions` - the `Sadld.Permissions` policy that decides which tool
      calls run (default `Sadld.Permissions.allow_all/0`)
    * `:system_prompt` - system prompt passed to the provider as `:system`
      (default `Sadld.SystemPrompt.build/1` of `:cwd`, built once at start
      so later edits to context files reach only new sessions)
    * `:compaction` - options for `Sadld.Compaction`, over its app config
    * `:plugins` - the session's `Sadld.Plugin`s (default
      `Sadld.Plugins.for_cwd/1` of `:cwd`)
    * `:parent_id` - the parent of a child session; see `create_child/1`
  """
  @spec start(keyword()) :: {:ok, id()} | {:error, term()}
  def start(opts) do
    id = new_id()

    session = %{
      id: id,
      cwd: Keyword.fetch!(opts, :cwd),
      model: Keyword.fetch!(opts, :model),
      parent_id: opts[:parent_id]
    }

    {:ok, info} = Store.create_session(session)

    case start_child(Keyword.merge(opts, id: id, created: info)) do
      {:ok, _pid} -> {:ok, id}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Brings back the stored session `id` and returns its info. A session that
  is not running is started with its stored `:cwd` and `:model` and its
  stored messages; one already running is left as it is.

  Takes the `:provider`, `:tools`, `:permissions`, `:compaction` and
  `:plugins` options of `start/1`.
  """
  @spec resume(id(), keyword()) :: {:ok, Store.session_info()} | {:error, :not_found | term()}
  def resume(id, opts) do
    with {:ok, info} <- Store.fetch_session(id) do
      stored = [id: id, cwd: info.cwd, model: info.model, parent_id: info.parent_id]

      case start_child(Keyword.merge(opts, stored)) do
        {:ok, _pid} -> {:ok, info}
        {:error, {:already_started, _pid}} -> {:ok, info}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Starts a child session of the running session `parent_id`, set up as the
  parent is (see the module docs), and returns its id. Its plugins hear
  `session.created` with the parent's id as `parentID`.
  """
  @spec create_child(id()) :: {:ok, id()} | {:error, :not_found | term()}
  def create_child(parent_id) do
    with {:ok, opts} <- call(parent_id, :child_opts),
         do: start(Keyword.put(opts, :parent_id, parent_id))
  end

  @doc """
  Deletes session `id` and its children, stopping any that run: a running
  turn is killed, and the plugins of each running session hear
  `session.deleted`. Fails with `:not_found` for a session not stored.
  """
  @spec delete(id()) :: :ok | {:error, :not_found}
  def delete(id) do
    sessions = Store.list_sessions()

    if Enum.any?(sessions, &(&1.id == id)) do
      # Children first, so none outlives its parent.
      for child <- Enum.reverse(tree(id, sessions)), do: call(child, :delete)
      {:ok, _deleted} = Store.delete_session(id)
      :ok
    else
      {:error, :not_found}
    end
  end

  # `id` and its descendants in `sessions`, each after its parent.
  defp tree(id, sessions) do
    children = for %{id: child, parent_id: ^id} <- sessions, do: child
    [id | Enum.flat_map(children, &tree(&1, sessions))]
  end

  @doc "Returns every stored session but the children, most recently updated first."
  @spec list() :: [Store.session_info()]
  def list, do: for(%{parent_id: nil} = info <- Store.list_sessions(), do: info)

  defp start_child(opts), do: DynamicSupervisor.start_child(@supervisor, {__MODULE__, opts})

  @doc false
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: via(Keyword.fetch!(opts, :id)))
  end

  @doc "Returns the pid of session `id`, or `nil` if none is running."
  @spec whereis(id()) :: pid() | nil
  def whereis(id) do
    case Registry.lookup(@registry, id) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  @doc """
  Starts a turn with the user's `text` and returns its turn id. Fails with
  `:busy` while another turn is running.

  Options:

    * `:synthetic` - marks the message as injected rather than typed
    * `:no_reply` - records the message without starting a turn, even
      while one runs, and returns `{:ok, nil}`
  """
  @spec send_message(id(), String.t(), keyword()) ::
          {:ok, String.t() | nil} | {:error, :busy | :not_found}
  def send_message(id, text, opts \\ []), do: call(id, {:send_message, text, opts})

  @typedoc "A turn's final reply: its text and the seq (position) of its message."
  @type reply :: %{seq: non_neg_integer(), text: String.t()}

  @doc """
  Starts a turn with `text`, as `send_message/3` does, and waits for it to
  end. Answers with the turn's final reply, or fails with `:cancelled`, or
  `{:failed, message}` when the turn fails or the session stops.

  Fails with `:busy` at once while another turn runs, rather than wait for
  it. So a plugin hook that prompts the session whose turn is waiting on
  the hook gets an error back instead of a deadlock.

  Takes the `:synthetic` option of `send_message/3`.
  """
  @spec prompt(id(), String.t(), keyword()) ::
          {:ok, reply()}
          | {:error, :busy | :not_found | :cancelled | {:failed, String.t()}}
  def prompt(id, text, opts \\ []) do
    GenServer.call(via(id), {:prompt, text, opts}, :infinity)
  catch
    :exit, {:noproc, _call} -> {:error, :not_found}
    :exit, {reason, _call} -> {:error, {:failed, "session stopped: #{inspect(reason)}"}}
  end

  @doc """
  Stops the running turn, which then ends with `stop_reason` `"cancelled"`.
  Does nothing when no turn is running.
  """
  @spec cancel(id()) :: :ok | {:error, :not_found}
  def cancel(id), do: call(id, :cancel)

  @doc """
  Answers the permission request for tool call `call_id`: `:allow` runs
  the tool, `:deny` fails it without running. Fails with `:not_pending`
  when that call is not waiting for an answer, which includes one already
  answered.
  """
  @spec permit(id(), String.t(), :allow | :deny) :: :ok | {:error, :not_pending | :not_found}
  def permit(id, call_id, decision) when decision in [:allow, :deny],
    do: call(id, {:permit, call_id, decision})

  @doc """
  Starts a turn that compacts the session's context now and returns its
  turn id. It summarizes everything but the recent tail, or the whole
  conversation when the tail is all there is; with nothing new to
  summarize it just ends. Fails with `:busy` while another turn is running.
  """
  @spec compact(id()) :: {:ok, String.t()} | {:error, :busy | :not_found}
  def compact(id), do: call(id, :compact)

  @doc """
  Runs slash command `name` (`Sadld.Commands`) with `arguments`, the text
  typed after it, and returns the id of the turn it starts. The turn first
  passes the expanded template through the plugins' `command.execute.before`
  hook, then records the result as the user message and carries on as a
  `send_message/2` turn would. Fails with `:unknown_command` when there is
  no such command and `:busy` while another turn is running.

  Options:

    * `:dirs` - the command directories (default `Sadld.Commands.dirs/0`)
  """
  @spec command(id(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, :busy | :not_found | :unknown_command}
  def command(id, name, arguments, opts \\ []) do
    case Commands.fetch(name, Keyword.get_lazy(opts, :dirs, &Commands.dirs/0)) do
      {:ok, template} ->
        call(id, {:command, name, arguments, Commands.expand(template, arguments)})

      :error ->
        {:error, :unknown_command}
    end
  end

  @doc """
  Asks the clients showing the session to exit, with an `app.exit`
  notification. The session itself keeps running.
  """
  @spec request_exit(id()) :: :ok | {:error, :not_found}
  def request_exit(id), do: call(id, :request_exit)

  @doc "Returns the session's message list, oldest first."
  @spec messages(id()) :: [Sadld.Provider.message()] | {:error, :not_found}
  def messages(id), do: call(id, :messages)

  @doc """
  Describes the session: its `id`, `cwd` and `model`, and `updated_at`, the
  UTC time its message list last changed (or it started).
  """
  @spec info(id()) :: info() | {:error, :not_found}
  def info(id), do: call(id, :info)

  @doc "Tells whether session `id` is running a turn."
  @spec status(id()) :: :busy | :idle | {:error, :not_found}
  def status(id), do: call(id, :status)

  @doc "Returns the ids of the running sessions."
  @spec running() :: [id()]
  def running, do: Registry.select(@registry, [{{:"$1", :_, :_}, [], [:"$1"]}])

  defp call(id, request) do
    GenServer.call(via(id), request)
  catch
    :exit, {:noproc, _call} -> {:error, :not_found}
  end

  defp via(id), do: {:via, Registry, {@registry, id}}

  defp new_id, do: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  @impl true
  def init(opts) do
    {provider, provider_opts} = Keyword.fetch!(opts, :provider)
    id = Keyword.fetch!(opts, :id)
    model = Keyword.fetch!(opts, :model)
    cwd = Keyword.fetch!(opts, :cwd)

    system_prompt =
      Keyword.get_lazy(opts, :system_prompt, fn -> Sadld.SystemPrompt.build(cwd) end)

    provider_opts =
      provider_opts
      |> Keyword.put(:model, model)
      |> Keyword.put(:system, system_prompt)

    state = %{
      id: id,
      cwd: cwd,
      model: model,
      provider: {provider, provider_opts},
      tools: Keyword.fetch!(opts, :tools),
      permissions: Keyword.get_lazy(opts, :permissions, &Permissions.allow_all/0),
      compaction_opts: Keyword.get(opts, :compaction, []),
      plugins: Keyword.get_lazy(opts, :plugins, fn -> Sadld.Plugins.for_cwd(cwd) end),
      messages: Store.messages(id),
      compaction: Store.latest_compaction(id),
      context_tokens: nil,
      updated_at: now(),
      parent_id: opts[:parent_id],
      turn: nil
    }

    if info = opts[:created] do
      Plugin.event(state.plugins, "session.created", %{"info" => Plugin.session(info)})
    end

    {:ok, state}
  end

  @impl true
  def handle_call({:send_message, text, opts}, _from, state) do
    message = user_message(text, opts)

    cond do
      opts[:no_reply] ->
        {:reply, {:ok, nil}, append_messages(state, [message])}

      state.turn != nil ->
        {:reply, {:error, :busy}, state}

      true ->
        turn_id = new_id()
        state = append_messages(state, [message])
        {:reply, {:ok, turn_id}, state, {:continue, {:start_turn, turn_id, {:chat, message}}}}
    end
  end

  def handle_call({:command, _name, _arguments, _text}, _from, %{turn: turn} = state)
      when turn != nil do
    {:reply, {:error, :busy}, state}
  end

  def handle_call({:command, name, arguments, text}, _from, state) do
    turn_id = new_id()
    job = {:command, name, arguments, text}
    {:reply, {:ok, turn_id}, state, {:continue, {:start_turn, turn_id, job}}}
  end

  def handle_call({:prompt, _text, _opts}, _from, %{turn: turn} = state) when turn != nil do
    {:reply, {:error, :busy}, state}
  end

  # Answered when the turn ends; see end_turn/2.
  def handle_call({:prompt, text, opts}, from, state) do
    message = user_message(text, opts)
    state = append_messages(state, [message])
    {:noreply, state, {:continue, {:start_turn, new_id(), {:chat, message}, from}}}
  end

  def handle_call(:child_opts, _from, state) do
    {_provider, provider_opts} = state.provider

    opts = [
      cwd: state.cwd,
      model: state.model,
      provider: state.provider,
      tools: state.tools,
      permissions: state.permissions,
      system_prompt: provider_opts[:system],
      compaction: state.compaction_opts,
      plugins: state.plugins
    ]

    {:reply, {:ok, opts}, state}
  end

  # Stops without ending the turn as a cancel would: a deleted session goes
  # neither idle nor busy.
  def handle_call(:delete, _from, state) do
    if state.turn, do: Task.shutdown(state.turn.task, :brutal_kill)
    info = Map.take(state, [:id, :cwd, :parent_id, :updated_at])
    Plugin.event(state.plugins, "session.deleted", %{"info" => Plugin.session(info)})
    {:stop, :normal, :ok, %{state | turn: nil}}
  end

  def handle_call(:compact, _from, %{turn: turn} = state) when turn != nil do
    {:reply, {:error, :busy}, state}
  end

  def handle_call(:compact, _from, state) do
    turn_id = new_id()
    {:reply, {:ok, turn_id}, state, {:continue, {:start_turn, turn_id, :compact}}}
  end

  def handle_call(:cancel, _from, %{turn: nil} = state), do: {:reply, :ok, state}

  def handle_call(:cancel, _from, %{turn: turn} = state) do
    Task.shutdown(turn.task, :brutal_kill)
    {:reply, :ok, end_turn(state, "cancelled")}
  end

  def handle_call({:permit, call_id, decision}, _from, %{turn: turn} = state) do
    if turn != nil and MapSet.member?(turn.asks, call_id) do
      send(turn.task.pid, {:permit, call_id, decision})
      {:reply, :ok, %{state | turn: %{turn | asks: MapSet.delete(turn.asks, call_id)}}}
    else
      {:reply, {:error, :not_pending}, state}
    end
  end

  def handle_call(:request_exit, _from, state) do
    notify(state, "app.exit", %{})
    {:reply, :ok, state}
  end

  def handle_call(:messages, _from, state), do: {:reply, state.messages, state}

  def handle_call(:status, _from, state),
    do: {:reply, if(state.turn, do: :busy, else: :idle), state}

  def handle_call(:info, _from, state) do
    {:reply, Map.take(state, [:id, :cwd, :model, :updated_at]), state}
  end

  @impl true
  def handle_continue({:start_turn, turn_id, job}, state),
    do: handle_continue({:start_turn, turn_id, job, nil}, state)

  # `waiter` is a `prompt/3` caller to answer when the turn ends, or nil.
  def handle_continue({:start_turn, turn_id, job, waiter}, state) do
    session = self()
    ctx = Map.take(state, [:messages, :compaction, :context_tokens])

    env =
      state
      |> Map.take([:id, :cwd, :model, :provider, :tools, :permissions, :plugins, :parent_id])
      |> Map.merge(%{compaction: state.compaction_opts, turn_id: turn_id})

    status(state, "busy")

    task =
      Task.Supervisor.async_nolink(@task_supervisor, fn ->
        report = &send(session, {:turn, turn_id, &1})

        case job do
          {:chat, prompt} ->
            run_turn(ctx, prompt, env, report)

          {:command, name, arguments, text} ->
            run_command(ctx, {name, arguments, text}, env, report)

          :compact ->
            run_compact(ctx, env, report)
        end
      end)

    turn = %{id: turn_id, task: task, usage: @zero_usage, asks: MapSet.new(), waiter: waiter}
    {:noreply, %{state | turn: turn}}
  end

  @impl true
  def handle_info({:turn, turn_id, event}, %{turn: %{id: turn_id}} = state) do
    {:noreply, handle_turn_event(event, state)}
  end

  # Stragglers from a cancelled turn.
  def handle_info({:turn, _turn_id, _event}, state), do: {:noreply, state}

  def handle_info({ref, result}, %{turn: %{task: %Task{ref: ref}}} = state) do
    Process.demonitor(ref, [:flush])

    case result do
      :completed -> {:noreply, end_turn(state, "completed")}
      {:error, reason} -> {:noreply, fail_turn(state, reason)}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{turn: %{task: %Task{ref: ref}}} = state) do
    {:noreply, fail_turn(state, reason)}
  end

  defp handle_turn_event({:notify, method, params}, state) do
    notify(state, method, Map.put(params, :turn_id, state.turn.id))
    state
  end

  defp handle_turn_event({:ask, call_id}, %{turn: turn} = state) do
    state = %{state | turn: %{turn | asks: MapSet.put(turn.asks, call_id)}}
    notify(state, "permission.request", %{turn_id: turn.id, call_id: call_id})
    state
  end

  defp handle_turn_event({:prompt, message}, state), do: append_messages(state, [message])

  defp handle_turn_event({:step, messages, usage}, state) do
    turn = %{state.turn | usage: add_usage(state.turn.usage, usage)}
    :ok = Store.append_messages(state.id, messages)
    %{add_step(state, messages, usage) | turn: turn, updated_at: now()}
  end

  defp handle_turn_event({:compacted, compaction, usage}, state) do
    :ok = Store.add_compaction(state.id, compaction)
    notify(state, "turn.compacted", %{turn_id: state.turn.id, summary: compaction.summary})
    Plugin.event(state.plugins, "session.compacted", %{"sessionID" => state.id})
    turn = %{state.turn | usage: add_usage(state.turn.usage, usage)}
    %{state | compaction: compaction, context_tokens: nil, turn: turn}
  end

  defp user_message(text, opts) do
    if opts[:synthetic],
      do: %{role: :user, content: text, synthetic: true},
      else: %{role: :user, content: text}
  end

  # What a `prompt/3` caller gets when its turn ends: the last assistant
  # message, which a completed turn has just appended.
  defp prompt_result(state, "completed", _error) do
    {message, seq} =
      state.messages
      |> Enum.with_index()
      |> Enum.reverse()
      |> Enum.find(fn {message, _seq} -> message.role == :assistant end)

    {:ok, %{seq: seq, text: message.content}}
  end

  defp prompt_result(_state, "cancelled", _error), do: {:error, :cancelled}
  defp prompt_result(_state, _stop_reason, error), do: {:error, {:failed, error}}

  defp append_messages(state, messages) do
    :ok = Store.append_messages(state.id, messages)
    %{state | messages: state.messages ++ messages, updated_at: now()}
  end

  defp now, do: DateTime.utc_now(:second)

  defp fail_turn(state, reason) do
    message = inspect(reason)
    notify(state, "error", %{code: @internal_error, message: message})

    Plugin.event(state.plugins, "session.error", %{
      "sessionID" => state.id,
      "error" => %{"name" => "UnknownError", "data" => %{"message" => message}}
    })

    end_turn(state, "error", message)
  end

  defp end_turn(%{turn: turn} = state, stop_reason, error \\ nil) do
    notify(state, "turn.end", %{turn_id: turn.id, stop_reason: stop_reason, usage: turn.usage})
    if turn.waiter, do: GenServer.reply(turn.waiter, prompt_result(state, stop_reason, error))
    status(state, "idle")
    Plugin.event(state.plugins, "session.idle", %{"sessionID" => state.id})
    %{state | turn: nil}
  end

  defp status(state, type) do
    Plugin.event(state.plugins, "session.status", %{
      "sessionID" => state.id,
      "status" => %{"type" => type}
    })
  end

  defp notify(state, method, params) do
    params = Map.put(params, :session_id, state.id)
    SessionEvents.broadcast(state.id, %Notification{method: method, params: params})
  end

  defp add_usage(a, b) do
    %{
      input_tokens: a.input_tokens + b.input_tokens,
      output_tokens: a.output_tokens + b.output_tokens
    }
  end

  # Adds a step's messages to `ctx` (the session state, or the turn task's
  # copy of it). The provider's usage for the step's request, plus its reply,
  # is the size of the context up to and including the reply; the tool
  # results after it are estimated when the size is next needed.
  defp add_step(ctx, step, usage) do
    context_tokens =
      if usage.input_tokens > 0,
        do: %{tokens: usage.input_tokens + usage.output_tokens, at: length(ctx.messages) + 1},
        else: nil

    %{ctx | messages: ctx.messages ++ step, context_tokens: context_tokens}
  end

  # The tokens the next request would send: the last reported size plus an
  # estimate of what came after it, or an estimate of the whole context when
  # there is no reported size since the session started or last compacted.
  defp context_size(%{context_tokens: %{tokens: tokens, at: at}} = ctx, _env),
    do: tokens + Compaction.estimate_tokens(Enum.drop(ctx.messages, at))

  defp context_size(ctx, %{provider: {_provider, provider_opts}}) do
    system = Keyword.get(provider_opts, :system) || ""
    context = Compaction.context(ctx.messages, ctx.compaction)
    Compaction.estimate_tokens(system) + Compaction.estimate_tokens(context)
  end

  # A chat turn, run inside the turn task. `report` sends an event to the
  # session. It offers the `task` tool (to a top-level session) and the
  # plugins' tools after the session's own, adds the user messages plugins
  # append to the prompt, then runs the steps.
  # Returns `:completed` or `{:error, reason}`.
  defp run_turn(ctx, prompt, %{provider: {_provider, provider_opts}} = env, report) do
    own = Keyword.get(provider_opts, :tools, [])
    builtin = if env.parent_id, do: own, else: own ++ [Subagent.spec()]
    plugin_tools = Plugin.tools(env.plugins, Enum.map(builtin, & &1.name))
    tools = builtin ++ Enum.map(plugin_tools, &elem(&1, 0))

    env = Map.put(env, :plugin_tools, Map.new(plugin_tools, fn {spec, p} -> {spec.name, p} end))
    env = if tools == own, do: env, else: put_provider_opt(env, :tools, tools)

    case chat_message(prompt, env) do
      [] ->
        run_steps(ctx, env, report)

      added ->
        report.({:step, added, @zero_usage})
        run_steps(add_step(ctx, added, @zero_usage), env, report)
    end
  end

  # A `command/4` turn: the plugins see the expanded command first, and
  # the text parts they leave become the turn's prompt.
  defp run_command(ctx, {name, arguments, text}, env, report) do
    input = %{"command" => name, "sessionID" => env.id, "arguments" => arguments}
    output = %{"parts" => [%{"type" => "text", "text" => text}]}

    parts = Plugin.hook(env.plugins, "command.execute.before", input, output)["parts"]

    texts =
      for %{"type" => "text", "text" => text} when is_binary(text) <- List.wrap(parts), do: text

    prompt = %{role: :user, content: Enum.join(texts, "\n\n")}

    report.({:prompt, prompt})
    run_turn(%{ctx | messages: ctx.messages ++ [prompt]}, prompt, env, report)
  end

  defp put_provider_opt(%{provider: {provider, opts}} = env, key, value),
    do: %{env | provider: {provider, Keyword.put(opts, key, value)}}

  # The turn loop. Before each request it compacts the context if that is
  # near the limit.
  defp run_steps(ctx, env, report) do
    with {:ok, ctx} <- maybe_compact(ctx, env, report),
         {:ok, reply} <- request(ctx, env, report) do
      %{text: text, tool_calls: tool_calls, usage: usage} = reply
      results = Enum.map(tool_calls, &run_tool(&1, Map.put(env, :report, report)))
      step = [%{role: :assistant, content: text, tool_calls: tool_calls} | results]
      report.({:step, step, usage})

      if tool_calls == [],
        do: :completed,
        else: run_steps(add_step(ctx, step, usage), env, report)
    end
  end

  defp request(ctx, %{provider: {provider, provider_opts}} = env, report) do
    on_text = &report.({:notify, "turn.delta", %{text: &1}})
    messages = Compaction.context(ctx.messages, ctx.compaction)

    opts =
      provider_opts
      |> Keyword.put(:on_text, on_text)
      |> put_system(system(provider_opts[:system], env))

    provider.chat(messages, opts)
  end

  # A `compact/1` turn: summarizes everything but the recent tail, or the
  # whole conversation when the tail is all there is.
  defp run_compact(ctx, env, report) do
    with {:ok, _ctx} <- compact(ctx, env, report, [force: true] ++ env.compaction, false),
         do: :completed
  end

  defp maybe_compact(ctx, env, report) do
    if Compaction.needed?(context_size(ctx, env), env.compaction),
      do: compact(ctx, env, report, env.compaction, true),
      else: {:ok, ctx}
  end

  # Compacts the context. `auto?` is false for a `compact/1` turn. Once
  # there is something to summarize, the plugins' compaction hook adds to
  # the summary prompt and the summary request is marked for their
  # `chat.message`. After a summary, `experimental.compaction.autocontinue`
  # runs. Its `enabled` is ignored: a turn carries on after compacting and
  # a `compact/1` turn never does.
  defp compact(ctx, env, report, opts, auto?) do
    opts = Keyword.put(opts, :before_summary, fn -> compacting(env, auto?) end)

    case Compaction.compact(ctx.messages, ctx.compaction, env.provider, opts) do
      {:ok, compaction, usage} ->
        autocontinue(env)
        report.({:compacted, compaction, usage})
        {:ok, %{ctx | compaction: compaction, context_tokens: nil}}

      :noop ->
        {:ok, ctx}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Runs `experimental.session.compacting`, then `chat.message` on a user
  # message holding one `compaction` part, which stands for the summary
  # request. Text parts plugins add to it are dropped: the summary request
  # offers no tools and is not part of the conversation. Returns the
  # options for `Compaction.summarize/4`.
  defp compacting(%{plugins: []}, _auto?), do: []

  defp compacting(%{id: id, turn_id: turn_id, plugins: plugins}, auto?) do
    output =
      Plugin.hook(plugins, "experimental.session.compacting", %{"sessionID" => id}, %{
        "context" => []
      })

    message_id = turn_id <> "_compaction"
    part = %{"id" => message_id <> "_0", "sessionID" => id, "messageID" => message_id}

    Plugin.hook(plugins, "chat.message", %{"sessionID" => id, "messageID" => message_id}, %{
      "message" => %{"id" => message_id, "sessionID" => id, "role" => "user"},
      "parts" => [Map.merge(part, %{"type" => "compaction", "auto" => auto?})]
    })

    context = for text when is_binary(text) <- List.wrap(output["context"]), do: text
    prompt = if is_binary(output["prompt"]), do: output["prompt"]
    [context: context, prompt: prompt]
  end

  defp autocontinue(%{plugins: []}), do: :ok

  defp autocontinue(%{id: id, plugins: plugins}) do
    Plugin.hook(plugins, "experimental.compaction.autocontinue", %{"sessionID" => id}, %{
      "enabled" => true
    })

    :ok
  end

  defp put_system(opts, nil), do: Keyword.delete(opts, :system)
  defp put_system(opts, system), do: Keyword.put(opts, :system, system)

  defp system(base, %{plugins: []}), do: base

  defp system(base, context) do
    input = %{"sessionID" => context.id, "model" => %{"id" => context.model}}

    output =
      Plugin.hook(context.plugins, "experimental.chat.system.transform", input, %{
        "system" => List.wrap(base)
      })

    case output do
      %{"system" => [_ | _] = parts} -> Enum.join(parts, "\n\n")
      _empty -> nil
    end
  end

  # The user messages that plugins append to the turn's prompt.
  defp chat_message(_prompt, %{plugins: []}), do: []

  defp chat_message(prompt, %{id: id, turn_id: turn_id} = context) do
    part =
      %{"id" => turn_id <> "_0", "sessionID" => id, "messageID" => turn_id, "type" => "text"}
      |> Map.put("text", prompt.content)
      |> then(&if prompt[:synthetic], do: Map.put(&1, "synthetic", true), else: &1)

    input = %{"sessionID" => id, "messageID" => turn_id}

    output = %{
      "message" => %{"id" => turn_id, "sessionID" => id, "role" => "user"},
      "parts" => [part]
    }

    context.plugins
    |> Plugin.hook("chat.message", input, output)
    |> Map.get("parts", [])
    |> Enum.drop(1)
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => text, "synthetic" => true} when is_binary(text) ->
        [%{role: :user, content: text, synthetic: true}]

      %{"type" => "text", "text" => text} when is_binary(text) ->
        [%{role: :user, content: text}]

      _other ->
        []
    end)
  end

  defp run_tool(call, %{report: report} = context) do
    report.({:notify, "tool.call", %{call_id: call.id, name: call.name, args: call.args}})

    result =
      case permission(call, context) do
        :allow -> execute(call, context)
        {:deny, by} -> {:error, "permission denied by " <> by}
      end

    {output, is_error} =
      case result do
        {:ok, output} -> {after_tool(call, output, context), false}
        {:error, output} -> {after_tool(call, output, context), true}
      end

    report.({:notify, "tool.result", %{call_id: call.id, output: output, is_error: is_error}})
    %{role: :tool, call_id: call.id, content: output, is_error: is_error}
  end

  defp execute(%{name: "task"} = call, %{parent_id: nil} = context),
    do: Subagent.run(call.args, context.id)

  defp execute(call, %{tools: {tools, tools_opts}} = context) do
    case Map.fetch(context.plugin_tools, call.name) do
      {:ok, {plugin, ref}} ->
        plugin.run_tool(ref, call, %{
          session_id: context.id,
          turn_id: context.turn_id,
          cwd: context.cwd
        })

      :error ->
        tools.run(call, context.cwd, tools_opts)
    end
  end

  defp after_tool(_call, output, %{plugins: []}), do: output

  defp after_tool(call, output, context) do
    input = %{
      "tool" => call.name,
      "sessionID" => context.id,
      "callID" => call.id,
      "args" => call.args
    }

    case Plugin.hook(context.plugins, "tool.execute.after", input, %{
           "title" => call.name,
           "output" => output,
           "metadata" => %{}
         }) do
      %{"output" => output} when is_binary(output) -> output
      _other -> output
    end
  end

  # Asking reports the call to the session, which broadcasts the request
  # and forwards the first client's answer here.
  defp permission(%{id: call_id} = call, %{permissions: permissions, report: report} = env) do
    parent_id = env.parent_id

    case Permissions.check(permissions, call) do
      :allow ->
        :allow

      :deny ->
        {:deny, "policy"}

      :ask when parent_id != nil ->
        {:deny, "policy: a child session has no client to ask"}

      :ask ->
        report.({:ask, call_id})

        receive do
          {:permit, ^call_id, :allow} -> :allow
          {:permit, ^call_id, :deny} -> {:deny, "the user"}
        end
    end
  end
end

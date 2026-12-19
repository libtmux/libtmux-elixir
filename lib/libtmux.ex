defmodule LibTmux do
  @moduledoc """
  Macro-free entry point delegating common `libtmux` workflows.

  Use `LibTmux` directly for everyday scripting, or call the underlying modules
  (`LibTmux.Server`, `LibTmux.Control`, `LibTmux.Snapshot`, `LibTmux.Selection`,
  `LibTmux.Session`, `LibTmux.Window`, `LibTmux.Pane`, `LibTmux.Ref`) when you
  want the full API surface.

  ## Examples

  ```elixir
  LibTmux.with_owned(fn server ->
    cmd = {:argv, ["/bin/cat"]}
    LibTmux.new_session!(server, "work", command: cmd)
    pane = server |> LibTmux.snapshot!() |> LibTmux.panes() |> LibTmux.one!()
    :ok = LibTmux.send_text!(server, pane, "hello")
    LibTmux.capture!(server, pane)
  end)
  ```
  """

  alias LibTmux.{
    Action,
    Capabilities,
    Capture,
    Client,
    Control,
    Error,
    Filter,
    Pane,
    Query,
    Ref,
    Schema,
    Selection,
    Server,
    Session,
    Snapshot,
    Window,
    WindowLink
  }

  @doc "Delegates to `LibTmux.Server.new/1`."
  @spec server([Server.option()]) :: Server.t()
  def server(options \\ []), do: Server.new(options)

  @doc "Delegates to `LibTmux.Server.start/1`."
  @spec start([Server.start_option()]) :: {:ok, Server.t()} | {:error, Error.t()}
  def start(options \\ []), do: Server.start(options)

  @doc "Delegates to `LibTmux.Server.with_owned/1`."
  @spec with_owned((Server.t() -> result)) :: result when result: term()
  def with_owned(fun), do: Server.with_owned(fun)

  @doc "Delegates to `LibTmux.Server.with_owned/2`."
  @spec with_owned([Server.start_option()], (Server.t() -> result)) :: result when result: term()
  def with_owned(options, fun), do: Server.with_owned(options, fun)

  @doc "Delegates to `LibTmux.Server.stop/2`."
  @spec stop(Server.t(), [{:timeout, 1..600_000}]) :: :ok | {:error, Error.t()}
  def stop(server, options \\ []), do: Server.stop(server, options)

  @doc "Delegates to `LibTmux.Server.snapshot/2`."
  @spec snapshot(Server.t(), [Capture.option()]) :: {:ok, Snapshot.t()} | {:error, Error.t()}
  def snapshot(server, options \\ []), do: Server.snapshot(server, options)

  @doc "Delegates to `LibTmux.Server.snapshot!/2`."
  @spec snapshot!(Server.t(), [Capture.option()]) :: Snapshot.t()
  def snapshot!(server, options \\ []), do: Server.snapshot!(server, options)

  @doc "Delegates to `LibTmux.Server.capabilities/2`."
  @spec capabilities(Server.t(), [Capabilities.option()]) ::
          {:ok, Capabilities.t()} | {:error, Error.t()}
  def capabilities(server, options \\ []), do: Server.capabilities(server, options)

  @doc "Delegates to `LibTmux.Server.capabilities!/2`."
  @spec capabilities!(Server.t(), [Capabilities.option()]) :: Capabilities.t()
  def capabilities!(server, options \\ []), do: Server.capabilities!(server, options)

  @doc "Delegates to `LibTmux.Server.new_session/3`."
  @spec new_session(Action.connection(), binary(), [Action.creation_option()]) ::
          {:ok, Action.result(Action.creation_value())} | {:error, Action.error()}
  def new_session(server, name, options \\ []), do: Server.new_session(server, name, options)

  @doc "Delegates to `LibTmux.Server.new_session!/3`."
  @spec new_session!(Action.connection(), binary(), [Action.creation_option()]) ::
          Action.creation_value()
  def new_session!(server, name, options \\ []), do: Server.new_session!(server, name, options)

  @doc "Delegates to `LibTmux.Control.with_connection/2`."
  @spec with_connection([Control.scope_option()], (Control.t() -> value)) ::
          {:ok, value} | {:error, Error.t() | Control.ScopeFailure.t(value)}
        when value: var
  def with_connection(options, callback), do: Control.with_connection(options, callback)

  @doc "Delegates to `LibTmux.Control.with_connection!/2`."
  @spec with_connection!([Control.scope_option()], (Control.t() -> value)) :: value
        when value: var
  def with_connection!(options, callback), do: Control.with_connection!(options, callback)

  @doc "Delegates to `LibTmux.Snapshot.sessions/1`."
  @spec sessions(Snapshot.t()) :: Selection.t(Session.t())
  def sessions(snapshot), do: Snapshot.sessions(snapshot)

  @doc "Delegates to `LibTmux.Snapshot.windows/1`."
  @spec windows(Snapshot.t()) :: Selection.t(Window.t())
  def windows(snapshot), do: Snapshot.windows(snapshot)

  @doc "Delegates to `LibTmux.Snapshot.panes/1`."
  @spec panes(Snapshot.t()) :: Selection.t(Pane.t())
  def panes(snapshot), do: Snapshot.panes(snapshot)

  @doc "Delegates to `LibTmux.Snapshot.window_links/1`."
  @spec window_links(Snapshot.t()) :: Selection.t(WindowLink.t())
  def window_links(snapshot), do: Snapshot.window_links(snapshot)

  @doc "Delegates to `LibTmux.Snapshot.clients/1`."
  @spec clients(Snapshot.t()) :: Selection.t(Client.t())
  def clients(snapshot), do: Snapshot.clients(snapshot)

  @doc "Delegates to `LibTmux.Selection.where/2`."
  @spec where(Selection.t(item), Filter.input()) :: Selection.t(item)
        when item: Schema.observation()
  def where(selection, criteria), do: Selection.where(selection, criteria)

  @doc "Delegates to `LibTmux.Selection.one/2`."
  @spec one(Selection.t(item), Filter.input()) :: {:ok, item} | {:error, Error.t()}
        when item: Schema.observation()
  def one(selection, criteria \\ []), do: Selection.one(selection, criteria)

  @doc "Delegates to `LibTmux.Selection.one!/2`."
  @spec one!(Selection.t(item), Filter.input()) :: item when item: Schema.observation()
  def one!(selection, criteria \\ []), do: Selection.one!(selection, criteria)

  @doc "Delegates to `LibTmux.Selection.one_or_nil/2`."
  @spec one_or_nil(Selection.t(item), Filter.input()) :: {:ok, item | nil} | {:error, Error.t()}
        when item: Schema.observation()
  def one_or_nil(selection, criteria \\ []), do: Selection.one_or_nil(selection, criteria)

  @doc "Delegates to `LibTmux.Selection.one_or_nil!/2`."
  @spec one_or_nil!(Selection.t(item), Filter.input()) :: item | nil
        when item: Schema.observation()
  def one_or_nil!(selection, criteria \\ []), do: Selection.one_or_nil!(selection, criteria)

  @doc "Delegates to `LibTmux.Session.new_window/4`."
  @spec new_window(Action.connection(), Session.target(), binary(), [Action.creation_option()]) ::
          {:ok, Action.result(Action.creation_value())} | {:error, Action.error()}
  def new_window(server, target, name, options \\ []),
    do: Session.new_window(server, target, name, options)

  @doc "Delegates to `LibTmux.Session.new_window!/4`."
  @spec new_window!(Action.connection(), Session.target(), binary(), [Action.creation_option()]) ::
          Action.creation_value()
  def new_window!(server, target, name, options \\ []),
    do: Session.new_window!(server, target, name, options)

  @doc "Delegates to `LibTmux.Pane.split/3`."
  @spec split(Action.connection(), Pane.target(), [Pane.split_option()]) ::
          {:ok, Action.result(Pane.split_value())} | {:error, Action.error()}
  def split(connection, target, options \\ []), do: Pane.split(connection, target, options)

  @doc "Delegates to `LibTmux.Pane.split!/3`."
  @spec split!(Action.connection(), Pane.target(), [Pane.split_option()]) :: Pane.split_value()
  def split!(connection, target, options \\ []), do: Pane.split!(connection, target, options)

  @doc "Delegates to `LibTmux.Pane.send_text/4`."
  @spec send_text(Action.connection(), Pane.target(), binary(), [Action.option()]) ::
          {:ok, Action.result(:ok)} | {:error, Action.error()}
  def send_text(connection, target, bytes, options \\ []),
    do: Pane.send_text(connection, target, bytes, options)

  @doc "Delegates to `LibTmux.Pane.send_text!/4`."
  @spec send_text!(Action.connection(), Pane.target(), binary(), [Action.option()]) :: :ok
  def send_text!(connection, target, bytes, options \\ []),
    do: Pane.send_text!(connection, target, bytes, options)

  @doc "Delegates to `LibTmux.Pane.send_keys/4`."
  @spec send_keys(Action.connection(), Pane.target(), [String.t()], [Action.option()]) ::
          {:ok, Action.result(:ok)} | {:error, Action.error()}
  def send_keys(connection, target, keys, options \\ []),
    do: Pane.send_keys(connection, target, keys, options)

  @doc "Delegates to `LibTmux.Pane.send_keys!/4`."
  @spec send_keys!(Action.connection(), Pane.target(), [String.t()], [Action.option()]) :: :ok
  def send_keys!(connection, target, keys, options \\ []),
    do: Pane.send_keys!(connection, target, keys, options)

  @doc "Delegates to `LibTmux.Pane.capture/3`."
  @spec capture(Server.t(), Pane.target(), [Pane.capture_option()]) ::
          {:ok, Action.result(binary())} | {:error, Error.t() | Action.CompletionError.t()}
  def capture(connection, target, options \\ []), do: Pane.capture(connection, target, options)

  @doc "Delegates to `LibTmux.Pane.capture!/3`."
  @spec capture!(Server.t(), Pane.target(), [Pane.capture_option()]) :: binary()
  def capture!(connection, target, options \\ []), do: Pane.capture!(connection, target, options)

  @doc "Delegates to `LibTmux.Pane.wait_for_text/4`."
  @spec wait_for_text(Server.t(), Pane.target(), binary(), [Pane.text_wait_option()]) ::
          {:ok, Action.result(binary())} | {:error, Error.t() | Action.CompletionError.t()}
  def wait_for_text(connection, target, text, options \\ []),
    do: Pane.wait_for_text(connection, target, text, options)

  @doc "Delegates to `LibTmux.Pane.wait_for_text!/4`."
  @spec wait_for_text!(Server.t(), Pane.target(), binary(), [Pane.text_wait_option()]) ::
          binary()
  def wait_for_text!(connection, target, text, options \\ []),
    do: Pane.wait_for_text!(connection, target, text, options)

  @doc "Delegates to `LibTmux.Window.select/3`."
  @spec select_window(Action.connection(), Window.target(), [Action.option()]) ::
          {:ok, Action.result(:ok)} | {:error, Action.error()}
  def select_window(server, target, options \\ []), do: Window.select(server, target, options)

  @doc "Delegates to `LibTmux.Window.select!/3`."
  @spec select_window!(Action.connection(), Window.target(), [Action.option()]) :: :ok
  def select_window!(server, target, options \\ []), do: Window.select!(server, target, options)

  @doc "Delegates to `LibTmux.Window.select_layout/4`."
  @spec select_layout(Action.connection(), Window.target(), Window.layout(), [Action.option()]) ::
          {:ok, Action.result(:ok)} | {:error, Action.error()}
  def select_layout(server, target, layout, options \\ []),
    do: Window.select_layout(server, target, layout, options)

  @doc "Delegates to `LibTmux.Window.select_layout!/4`."
  @spec select_layout!(Action.connection(), Window.target(), Window.layout(), [Action.option()]) ::
          :ok
  def select_layout!(server, target, layout, options \\ []),
    do: Window.select_layout!(server, target, layout, options)

  @doc "Delegates to `LibTmux.Window.move/5`."
  @spec move_window(
          Action.connection(),
          Window.target() | WindowLink.target(),
          Session.target(),
          0..2_147_483_647,
          [Window.move_option()]
        ) :: {:ok, Action.result(:ok)} | {:error, Action.error()}
  def move_window(server, source, destination, index, options \\ []),
    do: Window.move(server, source, destination, index, options)

  @doc "Delegates to `LibTmux.Window.move!/5`."
  @spec move_window!(
          Action.connection(),
          Window.target() | WindowLink.target(),
          Session.target(),
          0..2_147_483_647,
          [Window.move_option()]
        ) :: :ok
  def move_window!(server, source, destination, index, options \\ []),
    do: Window.move!(server, source, destination, index, options)

  @doc "Delegates to `LibTmux.Pane.select/3`."
  @spec select_pane(Action.connection(), Pane.target(), [Action.option()]) ::
          {:ok, Action.result(:ok)} | {:error, Action.error()}
  def select_pane(server, target, options \\ []), do: Pane.select(server, target, options)

  @doc "Delegates to `LibTmux.Pane.select!/3`."
  @spec select_pane!(Action.connection(), Pane.target(), [Action.option()]) :: :ok
  def select_pane!(server, target, options \\ []), do: Pane.select!(server, target, options)

  @doc "Delegates to `LibTmux.Pane.swap/4`."
  @spec swap_pane(Action.connection(), Pane.target(), Pane.target(), [Pane.swap_option()]) ::
          {:ok, Action.result(:ok)} | {:error, Action.error()}
  def swap_pane(server, source, destination, options \\ []),
    do: Pane.swap(server, source, destination, options)

  @doc "Delegates to `LibTmux.Pane.swap!/4`."
  @spec swap_pane!(Action.connection(), Pane.target(), Pane.target(), [Pane.swap_option()]) :: :ok
  def swap_pane!(server, source, destination, options \\ []),
    do: Pane.swap!(server, source, destination, options)

  @doc "Delegates to `LibTmux.Server.wait_for/3`."
  @spec wait_for(Server.t(), String.t(), [Server.wait_for_option()]) ::
          {:ok, Action.result(:ok)} | {:error, Action.error()}
  def wait_for(server, channel, options \\ []), do: Server.wait_for(server, channel, options)

  @doc "Delegates to `LibTmux.Server.wait_for!/3`."
  @spec wait_for!(Server.t(), String.t(), [Server.wait_for_option()]) :: :ok
  def wait_for!(server, channel, options \\ []), do: Server.wait_for!(server, channel, options)

  @doc "Delegates to `LibTmux.Ref.from_observation/1`."
  @spec ref(Schema.observation()) :: {:ok, Ref.t()} | {:error, Error.t()}
  def ref(observation), do: Ref.from_observation(observation)

  @doc "Delegates to `LibTmux.Ref.from_observation!/1`."
  @spec ref!(Schema.observation()) :: Ref.t()
  def ref!(observation), do: Ref.from_observation!(observation)

  @doc "Delegates to `LibTmux.Query.new/1`."
  @spec query(Schema.entity_selector()) :: Query.t()
  def query(entity), do: Query.new(entity)

  @doc "Delegates to `LibTmux.Query.fetch/3`."
  @spec fetch(Query.t(), Server.t(), [Capture.option()]) ::
          {:ok, Selection.t()} | {:error, Error.t()}
  def fetch(query, server, options \\ []), do: Query.fetch(query, server, options)

  @doc "Delegates to `LibTmux.Query.fetch!/3`."
  @spec fetch!(Query.t(), Server.t(), [Capture.option()]) :: Selection.t()
  def fetch!(query, server, options \\ []), do: Query.fetch!(query, server, options)
end

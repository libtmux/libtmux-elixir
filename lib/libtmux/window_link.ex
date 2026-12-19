defmodule LibTmux.WindowLink do
  @moduledoc """
  An observed session/index/window binding with an explicit unlink action.

  A binding identifies a slot and physical window, with the same key after
  the same window is relinked there. Capture again to see any changes.
  """
  @enforce_keys [:id, :server_instance]
  defstruct [
    :id,
    :server_instance,
    session_id: :unloaded,
    window_id: :unloaded,
    index: :unloaded,
    active: :unloaded
  ]

  @typedoc "A captured session/index/window binding, including its session-relative active state."
  @type t :: %__MODULE__{
          id: {String.t(), non_neg_integer(), String.t()},
          server_instance: String.t(),
          session_id: LibTmux.Schema.observed(String.t()),
          window_id: LibTmux.Schema.observed(String.t()),
          index: LibTmux.Schema.observed(non_neg_integer()),
          active: LibTmux.Schema.observed(boolean())
        }

  @typedoc "A window-link reference or captured window-link observation."
  @type target :: LibTmux.Ref.t() | t()

  @doc """
  Removes one observed session/index/window binding.

  tmux checks the full tuple and unlinks in the same command queue. A missing
  or reoccupied slot returns `:stale_target`. tmux refuses removal of
  the physical window's final link, and may close a session that loses its
  sole window while the window remains linked elsewhere.

  This action uses a Server with the usual incarnation check/use race.
  A Control connection returns `:unsupported_transport`. A grouped session
  returns `:grouped_session`, since unlinking would also change its peers.
  The default timeout is 5000ms. A newly created binding with the same
  tuple is indistinguishable from the original.

  See the [worked example](one-shot-actions.html#share-a-physical-window).
  """
  @spec unlink(LibTmux.Action.connection(), target(), [LibTmux.Action.membership_option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def unlink(connection, ref, options \\ []),
    do: LibTmux.Action.run(:unlink_window, connection, ref, nil, options)

  @doc "Returns `:ok` for a completed unlink or raises the action error."
  @spec unlink!(LibTmux.Action.connection(), target(), [
          LibTmux.Action.membership_option()
        ]) :: :ok
  def unlink!(connection, ref, options \\ []),
    do: connection |> unlink(ref, options) |> LibTmux.Action.unwrap()
end

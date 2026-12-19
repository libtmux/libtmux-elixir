defmodule LibTmux.Hook do
  @moduledoc """
  Sets and shows a built-in hook on a one-shot tmux server descriptor.

  Choose a global setting or an exact observed reference. The daemon's
  release selects the catalogue in `LibTmux.Settings`. tmux executes the
  hook in its own context after it is set. Target lifetime and alias
  requirements are the same as for `LibTmux.Option`.
  """

  alias LibTmux.{Command, Error, Option, Server, Settings, SettingsTarget}
  alias LibTmux.Transport.OneShot

  @doc """
  Replaces the named hook's command array with one trusted tmux command.

  The result records that tmux accepted the change. It does not say that
  a later hook fired or that a program it starts has finished.
  """
  @spec set(Server.t(), Option.target(), String.t(), Command.t(), [Option.timeout_option()]) ::
          {:ok, OneShot.result()} | {:error, Error.t()}
  def set(server, target, name, command, options \\ []) do
    with {:ok, rendered} <- render(command),
         {:ok, state} <- prepare(server, target, name, options) do
      SettingsTarget.run(state, "set-hook", state.flags ++ ["--", name, rendered])
    end
  end

  @doc "Replaces the named hook's command array or raises `LibTmux.Error`."
  @spec set!(Server.t(), Option.target(), String.t(), Command.t(), [Option.timeout_option()]) ::
          OneShot.result()
  def set!(server, target, name, command, options \\ []) do
    case set(server, target, name, command, options) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  @doc "Shows the hook in tmux's native command-array notation."
  @spec show(Server.t(), Option.target(), String.t(), [Option.timeout_option()]) ::
          {:ok, OneShot.result()} | {:error, Error.t()}
  def show(server, target, name, options \\ []) do
    with {:ok, state} <- prepare(server, target, name, options) do
      SettingsTarget.run(state, "show-hooks", state.flags ++ ["--", name])
    end
  end

  @doc "Shows the hook in tmux's native command-array notation or raises `LibTmux.Error`."
  @spec show!(Server.t(), Option.target(), String.t(), [Option.timeout_option()]) ::
          OneShot.result()
  def show!(server, target, name, options \\ []) do
    case show(server, target, name, options) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  defp prepare(server, target, name, given) do
    with {:ok, options} <- SettingsTarget.options(given, timeout: 5000),
         {:ok, state} <- SettingsTarget.open(server, target, options[:timeout]),
         {:ok, hook} <- Settings.fetch_hook(name, state.release),
         :ok <- SettingsTarget.scoped(state, hook),
         :ok <- SettingsTarget.verify_target(state) do
      {:ok, state}
    end
  end

  defp render(%Command{} = command) do
    {:ok, Command.render(command)}
  rescue
    ArgumentError -> SettingsTarget.error(:invalid_argument, [:hook, :command])
  end

  defp render(_command), do: SettingsTarget.error(:invalid_argument, [:hook, :command])
end

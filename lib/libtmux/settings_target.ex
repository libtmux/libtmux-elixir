defmodule LibTmux.SettingsTarget do
  @moduledoc false

  alias LibTmux.{Command, Control, Deadline, Error, Options, ProcessIdentity, Ref, Server}
  alias LibTmux.Server.Probe

  def open(%Server{} = server, target, timeout) do
    with {:ok, timeout} <- Options.timeout(timeout) do
      deadline = Deadline.new(timeout)

      with {:ok, scope, flags, ref} <- target(target),
           {:ok, state} <- probe(server, ref, deadline) do
        {:ok, Map.merge(state, %{scope: scope, flags: flags, target: target})}
      end
    else
      _ -> error(:invalid_argument, [:timeout])
    end
  end

  def open(%Control{}, _target, _timeout), do: error(:unsupported_transport, [:server])
  def open(_server, _target, _timeout), do: error(:invalid_argument, [:server])

  def options(given, defaults) do
    with :ok <- Options.keyword(given),
         {:ok, options} <- Keyword.validate(given, defaults) do
      {:ok, options}
    else
      _ -> error(:invalid_argument, [:options])
    end
  end

  def scoped(%{scope: scope}, %{scopes: scopes}) do
    if scope in scopes, do: :ok, else: error(:invalid_scope, [:target])
  end

  def inherited(%{target: %Ref{entity: :session}}), do: {:ok, ["-g"], nil}
  def inherited(%{target: %Ref{entity: :window}}), do: {:ok, ["-g", "-w"], nil}

  def inherited(%{target: %Ref{entity: :pane, id: id}}), do: {:ok, ["-w", "-t", id], id}

  def inherited(_state), do: :unset

  def verify_target(%{target: %Ref{id: id}} = state) do
    with {:ok, _} <- run(state, "has-session", ["-t", id]), do: :ok
  end

  def verify_target(_global), do: :ok

  def run(state, name, arguments) do
    run(state, Command.new(name, arguments))
  rescue
    ArgumentError -> error(:invalid_argument, [:command])
  end

  def run(%{server: server, deadline: deadline}, %Command{} = command) do
    case Deadline.remaining(deadline) do
      0 ->
        {:error, %Error{kind: :timeout, phase: :command, certainty: :no_write}}

      _remaining ->
        with {:ok, _payload} <- Server.prepare_command(server, command),
             do: Server.run(server, command, deadline: deadline)
    end
  end

  def error(kind, path), do: {:error, %Error{kind: kind, certainty: :no_write, path: path}}

  defp target(:server), do: {:ok, :server, ["-s"], nil}
  defp target(:global_session), do: {:ok, :session, ["-g"], nil}
  defp target(:global_window), do: {:ok, :window, ["-g", "-w"], nil}

  defp target(%Ref{entity: entity, id: id} = ref) when entity in [:session, :window, :pane] do
    with :ok <- Ref.validate(ref, ref.server_instance) do
      flags = %{session: [], window: ["-w"], pane: ["-p"]}
      {:ok, entity, flags[entity] ++ ["-t", id], ref}
    end
  end

  defp target(_target), do: error(:invalid_target, [:target])

  defp probe(server, ref, deadline) do
    with {:ok, release, pid} <- Probe.profile(server, deadline),
         :ok <- verify_ref(ref, pid) do
      {:ok, %{server: server, deadline: deadline, release: release}}
    end
  end

  defp verify_ref(nil, _pid), do: :ok

  defp verify_ref(ref, pid) do
    with {:ok, instance} <- ProcessIdentity.read(pid), do: Ref.validate(ref, instance)
  end
end

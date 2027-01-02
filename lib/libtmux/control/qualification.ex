defmodule LibTmux.Control.Qualification do
  @moduledoc false

  alias LibTmux.{Capabilities, Codec, Deadline, Error, Format, Server}
  alias LibTmux.Server.{Daemon, Probe}

  # The claim's first release is the first upstream one containing 31c93c4
  # (control client cleanup).
  @claim "control-mode"
  @max_executable_bytes 64 * 1024 * 1024
  def since, do: Capabilities.claim(@claim)["since"]

  def assess(true, _pid, _digest, _deadline), do: decision(:qualified, :upstream_release)
  def assess(false, _pid, nil, _deadline), do: decision(:unverified, :backport_required)

  def assess(false, pid, digest, deadline) do
    case File.open("/proc/#{pid}/exe", [:read, :binary, :raw], fn file ->
           hash(file, :crypto.hash_init(:sha256), @max_executable_bytes, deadline)
         end) do
      {:ok, ^digest} -> decision(:qualified, :verified_backport)
      {:ok, hash} when is_binary(hash) -> decision(:unverified, :digest_mismatch)
      _ -> decision(:unverified, :unreadable_executable)
    end
  end

  defp decision(state, evidence), do: %{state: state, evidence: evidence, since: since()}

  defp hash(file, context, remaining, deadline) do
    if Deadline.remaining(deadline) > 0 do
      case :file.read(file, min(65_536, remaining + 1)) do
        {:ok, chunk} when byte_size(chunk) <= remaining ->
          hash(file, :crypto.hash_update(context, chunk), remaining - byte_size(chunk), deadline)

        :eof ->
          context |> :crypto.hash_final() |> Base.encode16(case: :lower)

        _ ->
          :unavailable
      end
    end
  end

  def target(%Server{daemon: owner} = server, deadline) when is_pid(owner) do
    with {:ok, identity} <- Daemon.control_identity(server, Deadline.remaining(deadline)) do
      {:ok, server.socket, identity}
    end
  end

  def target(server, deadline) do
    with {:ok, report} <- Capabilities.observe_deadline(server, deadline, false),
         :ok <- require_cleanup(report),
         {:ok, socket} <- socket(server, deadline) do
      {:ok, socket, report.daemon_witness}
    else
      {:error, %Error{kind: :unsupported_version} = error} ->
        remedy = "Use a recognized upstream tmux release or use Server.run/3."
        {:error, %{error | details: Map.put(error.details, :remedy, remedy)}}

      error ->
        error
    end
  end

  defp require_cleanup(%{borrowed_control: %{state: :qualified}}), do: :ok

  defp require_cleanup(report) do
    {:error,
     %Error{
       kind: :unsupported_feature,
       phase: :connect,
       certainty: :no_write,
       path: [:borrowed_control],
       details:
         Map.merge(report.borrowed_control, %{
           observed: report.daemon_version,
           remedy:
             "Use tmux #{since()} or newer, supply a verified control_backport_sha256, or use Server.run/3."
         })
     }}
  end

  defp socket(%Server{socket: path}, _deadline) when is_binary(path), do: {:ok, path}

  # Let tmux resolve -L, TMUX and the default under its own TMUX_TMPDIR. The
  # native launcher will verify the socket's peer against the daemon witness.
  defp socket(server, deadline) do
    with {:ok, %{exit_status: 0, stderr: "", stdout: output, cleanup: :retired}} <-
           Server.run(server, Probe.command(Format.field("socket_path")),
             deadline: deadline,
             max_stdout_bytes: 512,
             max_stderr_bytes: 256
           ),
         {:ok, path} <- Codec.decode_field(output, :bytes, encoding: :escaped_v1),
         true <- Server.valid_socket?(%{server | socket: path, socket_name: nil}) do
      {:ok, path}
    else
      {:error, _} = error -> error
      _ -> {:error, %Error{kind: :identity_unavailable, phase: :connect, certainty: :no_write}}
    end
  end
end

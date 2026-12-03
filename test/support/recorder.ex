defmodule LibTmux.Test.Recorder do
  @moduledoc false

  # Keep the compiler and the host environment outside the transport deadline.
  def build do
    name = "oneshot-peer-#{System.unique_integer([:positive])}"
    path = Path.join(System.fetch_env!("TMUX_TMPDIR"), name)
    source = Path.join(__DIR__, "oneshot_peer.c")
    cc = System.get_env("CC", "cc")

    case System.cmd(cc, ["-std=c11", "-Wall", "-Wextra", "-Werror", "-o", path, source],
           stderr_to_stdout: true
         ) do
      {_output, 0} -> path
      {output, status} -> raise "fixture compiler exited #{status}: #{output}"
    end
  end
end

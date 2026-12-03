defmodule LibTmux.CaptureExampleIntegrationTest do
  use ExUnit.Case, async: true
  alias LibTmux.Test.TmuxPath
  alias LibTmux.Transport.OneShot

  @moduletag :integration
  @moduletag reason: "Checks the advanced example's primary stack and separate cleanup report"

  test "the example preserves the first close failure when retiring the scope also fails" do
    dir = TmuxPath.private_directory(System.tmp_dir!(), "ltx-primary")
    on_exit(fn -> File.rm_rf!(dir) end)
    env = TmuxPath.environment(TmuxPath.executable(), Path.join(dir, "bin"), dir)
    example = Path.expand("../examples/capture_and_read.exs", __DIR__)
    ebin = :code.which(LibTmux.Control) |> to_string() |> Path.dirname()

    fault = ~S"""
    defmodule CaptureFailureCase do
      def run do
        alias LibTmux.{Control, Error, Server}
        Logger.configure(level: :emergency)

        Server.with_owned([executable: System.find_executable("tmux")], fn server ->
          %{id: session} = Server.new_session!(server, "primary", command: {:argv, ["/bin/cat"]})
          opts = [server: server, lane: :host_qualified, session: {:existing, session}]
          try do
            CaptureRead.step!(:connect, fn ->
              Control.with_connection(opts, fn control ->
                {:ok, %{roles: roles}} = LibTmux.Control.Births.snapshot(control.endpoint.births)
                guardian = :sys.get_state(roles.guardian)
                {:os_pid, helper} = Port.info(guardian.handle, :os_pid)
                identities = Enum.map([helper, guardian.child], &LibTmux.Test.Processes.identity!/1)
                Process.put(:native, identities)
                root = control.owner
                monitor = Process.monitor(root)
                Process.exit(root, :kill)
                receive do
                  {:DOWN, ^monitor, :process, ^root, _} -> :ok
                after
                  1000 -> raise "control root survived"
                end

                try do
                  CaptureRead.step!(:close, fn ->
                    {:error, %Error{kind: :timeout, phase: :close}}
                  end)
                rescue
                  error ->
                    Process.put(:original_stack, __STACKTRACE__)
                    reraise error, __STACKTRACE__
                end
              end)
            end)
            raise "primary failure was lost"
          rescue
            error in Error ->
              %Error{kind: :timeout, phase: :close} = error
              :ok = LibTmux.Test.Processes.await_exit(Process.get(:native), 1500)
              original = Process.get(:original_stack)
              unless original == __STACKTRACE__ do
                raise "expected original stack #{inspect(original)}, got #{inspect(__STACKTRACE__)}"
              end
          end
        end)
      end
    end
    CaptureFailureCase.run()
    """

    assert {:ok, result} =
             OneShot.run(
               System.find_executable("elixir"),
               ["-pa", ebin, "-r", example, "-e", fault],
               timeout: 15_000,
               env: env
             )

    assert result.cleanup == :retired
    assert result.exit_status == 0, result.stderr
    assert result.stderr =~ ~r/close after [0-9]+ ms: .*timeout/
    assert result.stderr =~ ~r/cleanup after [0-9]+ ms: .*cleanup_unknown/
    assert File.ls!(dir) == ["bin"]
  end
end

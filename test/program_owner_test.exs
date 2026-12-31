defmodule LibTmux.ProgramOwnerTest do
  use ExUnit.Case, async: true

  alias LibTmux.Deadline
  alias LibTmux.Program.Owner

  # The release frame of a program with no environment override.
  @no_environment <<"G", 0, 0::16>>

  test "the gate opens under the monitored socket owner and creator death closes it" do
    {listener, port} = listener()
    parent = self()

    {creator, creator_monitor} =
      spawn_monitor(fn ->
        {:ok, socket} = connect(port)
        send(parent, {:socket, socket})
        Owner.attach(socket, self(), parent, ["A=1", "LONG=two\nlines"], Deadline.new(2_000))
      end)

    {:ok, peer} = :gen_tcp.accept(listener, 1_000)
    assert_receive {:socket, socket}
    # `G`, two entries, 19 bytes, then each entry and its NUL.
    assert {:ok, <<"G", 2, 19::16, "A=1", 0, "LONG=two\nlines", 0>>} =
             :gen_tcp.recv(peer, 23, 1_000)

    assert {:connected, owner} = Port.info(socket, :connected)
    assert owner != creator
    owner_monitor = Process.monitor(owner)
    assert :releasing = GenServer.call(owner, :result)

    Process.exit(creator, :kill)
    assert_receive {:DOWN, ^creator_monitor, :process, ^creator, :killed}
    assert {:error, :closed} = :gen_tcp.recv(peer, 1, 1_000)
    assert_receive {:DOWN, ^owner_monitor, :process, ^owner, :normal}
  end

  test "an expired fork handshake disposes the provisional owner" do
    {listener, port} = listener()
    parent = self()

    creator =
      Task.async(fn ->
        {:ok, socket} = connect(port)
        send(parent, {:socket, socket})
        result = Owner.attach(socket, self(), parent, [], Deadline.new(500))

        receive do
          :result -> result
        end
      end)

    {:ok, peer} = :gen_tcp.accept(listener, 1_000)
    assert_receive {:socket, socket}
    assert {:ok, @no_environment} = :gen_tcp.recv(peer, 4, 1_000)
    assert {:connected, owner} = Port.info(socket, :connected)
    owner_monitor = Process.monitor(owner)

    assert {:error, :closed} = :gen_tcp.recv(peer, 1, 1_000)
    assert_receive {:DOWN, ^owner_monitor, :process, ^owner, :killed}
    send(creator.pid, :result)
    assert {:error, :timeout} = Task.await(creator, 1_000)
  end

  test "a pre-fork launcher failure keeps its errno" do
    {listener, port} = listener()
    parent = self()

    creator =
      Task.async(fn ->
        {:ok, socket} = connect(port)
        Owner.attach(socket, self(), parent, [], Deadline.new(2_000))
      end)

    {:ok, peer} = :gen_tcp.accept(listener, 1_000)
    assert {:ok, @no_environment} = :gen_tcp.recv(peer, 4, 1_000)
    assert :ok = :gen_tcp.send(peer, "X 11\n")
    assert {:error, {:launch_failed, 11}} = Task.await(creator)
    assert {:error, :closed} = :gen_tcp.recv(peer, 1, 1_000)
  end

  for reason <- [:normal, :kill] do
    @reason reason

    test "#{reason} owner exit retires its running completion signal" do
      {owner, peer} = running_owner()
      assert {:pending, completion} = GenServer.call(owner, :join)
      monitor = Process.monitor(completion)

      if @reason == :normal do
        assert :ok = GenServer.stop(owner)
      else
        Process.exit(owner, :kill)
      end

      assert {:error, :closed} = :gen_tcp.recv(peer, 1, 1_000)
      assert_receive {:DOWN, ^monitor, :process, ^completion, _reason}, 1_000
    end
  end

  test "channel loss wakes joiners while the owner retains the cleanup uncertainty" do
    {owner, peer} = running_owner()
    assert {:pending, completion} = GenServer.call(owner, :join)
    monitor = Process.monitor(completion)

    assert :ok = :gen_tcp.close(peer)
    assert_receive {:DOWN, ^monitor, :process, ^completion, _reason}, 1_000
    assert :ok = Owner.wait_for_completion(completion, Deadline.new(1_000))
    assert {:error, {:unknown_cleanup, :closed}} = GenServer.call(owner, :join)
  end

  defp running_owner do
    {listener, port} = listener()
    parent = self()

    creator =
      Task.async(fn ->
        {:ok, socket} = connect(port)
        Owner.attach(socket, parent, parent, [], Deadline.new(2_000))
      end)

    {:ok, peer} = :gen_tcp.accept(listener, 1_000)
    assert {:ok, @no_environment} = :gen_tcp.recv(peer, 4, 1_000)
    assert :ok = :gen_tcp.send(peer, "S 123\n")
    assert {:ok, owner, 123} = Task.await(creator)
    {owner, peer}
  end

  defp listener do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(listener)
    {listener, port}
  end

  defp connect(port) do
    :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, packet: :line, active: false], 1_000)
  end
end

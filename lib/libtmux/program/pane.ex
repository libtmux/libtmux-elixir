defmodule LibTmux.Program.Pane do
  @moduledoc false

  alias LibTmux.{Action, Capabilities, Command, Deadline, Error, ProcessIdentity, Server}

  @generation_option "@libtmux_program_generation"
  # What the pane ran at setup. A respawn changes the start command and a pane
  # emptied from tmux 3.8a has no terminal, both before any hook runs.
  @origin_option "@libtmux_program_origin"
  @origin ~S(#{pane_tty} #{pane_start_command})
  @same_origin "\#{==:#{@origin},\#{#{@origin_option}}}"
  # The launcher exits 0 or 122 in the program's pane, and a hangup does not end
  # it. In a respawned pane it exits 121 (`PROGRAM_PANE_LOST` in
  # `c_src/owned_io.c`). If that pane is emptied first, signal 1 ends it, or
  # tmux exits 1 before it starts.
  @kept ~S"#{&&:#{m/r:^(0|122)?$,#{pane_dead_status}},#{!=:#{pane_dead_signal},1}}"
  # The generation while the pane is still the program's, otherwise nothing. tmux
  # compares the values as text and never expands a format inside them.
  @mark "\#{?\#{&&:#{@same_origin},#{@kept}},\#{#{@generation_option}},}"
  @pane_state ~S(#{pane_id}:#{pane_pid}:#{pane_dead}:) <> @mark
  @accepted "libtmux-program "
  @absent "libtmux-program pane absent"
  @replaced "libtmux-program pane replaced"
  @screen_limit 65_536
  @poll_ms 10
  # A tmux client sends a command in one 16,384-byte message. Its header takes
  # 16 bytes and the argument count 4; each argument costs its bytes and a NUL.
  @client_command_bytes 16_364

  # Whether a pane runs the launcher that has this name for its socket: the name
  # is in the command of one start alone. tmux puts a word of the command in
  # quotes if it needs them.
  def launched(channel) do
    first = ~S/("([^"\\]|\\.)*"|'[^']*'|[^ "']+)/
    path = ~S/("([^"\\]|\\.)*|'[^']*|[^ "']*)/
    command = "^" <> first <> " --program-pane " <> path <> "/" <> channel <> ~S/["']? /
    ~S(#{m/r:) <> command <> ~S(,#{pane_start_command}})
  end

  def split(server, target, daemon_witness, command, deadline) do
    state = %{server: server, daemon_witness: daemon_witness}

    case native(state, command, deadline) do
      {:ok, %{stderr: stderr} = reply} when stderr != "" ->
        {:error, refused(reply)}

      {:ok, %{stdout: ""}} ->
        failure(:program_pane_unavailable, :split, :no_write)

      {:ok, reply} ->
        created(reply.stdout, target.server_instance)

      {:error, %Error{kind: :command_error, details: reply}} ->
        {:error, refused(reply)}

      {:error, _} = error ->
        error
    end
  end

  defp created(<<@accepted, "\n", record::binary>>, instance),
    do: Action.decode_split_process(record, instance)

  defp created(<<@accepted, _::binary>>, _instance),
    do: failure(:invalid_reply, :split, :acknowledged)

  defp created(_output, _instance), do: failure(:invalid_reply, :split, :observed)

  # A hook of the user can print a line about another pane and can turn the
  # client's exit status into 0. tmux's own error is on the other stream.
  defp refused(reply) do
    details = reply |> Map.delete(:stdout) |> Map.put_new(:code, :other)
    %Error{kind: :command_error, phase: :command, details: details}
  end

  def bind_split(target, daemon_witness, command) do
    condition = matches(daemon_witness, ~S(#{pane_id}), target.id)
    # A respawn keeps the target's ID, so a gap before the split does no harm.
    guarded = guarded_command(target, condition, [receipt(), command])
    packed = Enum.reduce(Command.argv(guarded), 0, &(byte_size(&1) + 1 + &2))

    if packed > @client_command_bytes,
      do: failure(:invalid_program_argv, :validation, :no_write, %{reason: :command_too_large}),
      else: {:ok, guarded}
  rescue
    ArgumentError ->
      failure(:invalid_program_argv, :validation, :no_write, %{reason: :invalid_encoding})
  end

  def setup(pending, deadline) do
    id = pending.pane.id
    clear = Command.new("set-option", ["-p", "-u", "-t", id, @generation_option])
    hook = Command.new("set-hook", ["-p", "-t", id, "pane-created", Command.render(clear)])

    commands = [
      Command.new("set-option", ["-p", "-F", "-t", id, @origin_option, @origin]),
      hook,
      Command.new("set-option", ["-p", "-t", id, @generation_option, pending.generation]),
      Command.new("set-option", ["-p", "-t", id, "remain-on-exit", "on"]),
      Command.new("set-option", ["-p", "-t", id, "remain-on-exit-format", ""])
    ]

    guard(pending, unmarked(pending), commands, deadline, :retain_screen)
  end

  def remove_startup(pending, deadline) do
    %{launcher: launcher, generation: generation, launcher_instance: instance} = pending
    retired = dead(pending)

    condition =
      if is_binary(instance) and ProcessIdentity.read(launcher) == {:ok, instance} do
        # A failed setup may leave the original launcher before or after assigning its mark.
        active = either(unmarked(pending), live(pending, generation))
        either(active, retired)
      else
        retired
      end

    case remove(pending, condition, deadline) do
      {:error, %Error{kind: :program_pane_unavailable}} = error ->
        retry_if_draining(pending, error, deadline)

      outcome ->
        outcome
    end
  end

  defp retry_if_draining(pending, error, deadline) do
    command = Command.new("display-message", ["-p", "-t", pending.pane.id, @pane_state])
    draining = "#{pending.pane.id}::0:#{pending.generation}\n"

    case native(pending, command, deadline) do
      {:ok, %{stdout: ^draining}} ->
        Process.sleep(min(@poll_ms, Deadline.remaining(deadline)))
        remove_startup(pending, deadline)

      _ ->
        error
    end
  end

  # The caller has the program's exit. A replaced pane then holds nothing of it.
  def remove_retired(program, deadline) do
    case remove(program, dead(program), deadline) do
      {:error, %Error{kind: :program_pane_unavailable} = error} ->
        if replaced?(program, deadline),
          do: {:error, %{error | details: %{pane_cleanup: :replaced}}},
          else: {:error, error}

      outcome ->
        outcome
    end
  end

  defp remove(program, condition, deadline) do
    command = Command.new("kill-pane", ["-t", program.pane.id])

    case guard(program, condition, [command], deadline, :pane_cleanup) do
      {:error, _} = error -> confirm_absence(program, deadline, error)
      removed -> removed
    end
  end

  defp confirm_absence(program, deadline, error) do
    # A pane ends with its server. tmux 3.8 lets if-shell test a missing exact
    # target. A replacement still has the same pane ID.
    pane_matches = ~S(#{==:#{pane_id},) <> program.pane.id <> "}"

    if Capabilities.daemon_gone?(program.daemon_witness) or
         confirmed?(program, pane_matches, "0", @absent, deadline),
       do: {:ok, ""},
       else: error
  end

  # Only a pane that had the mark can prove a replacement, so a startup handle
  # does not qualify.
  defp replaced?(program, deadline) do
    state = ~S(#{pane_id}:) <> ours(program)
    confirmed?(program, state, "#{program.pane.id}:0", @replaced, deadline)
  end

  # Setup marks the pane, and most replacements lose the mark. The others lose
  # the exit status. tmux stores it in the step that reaps the launcher, so a
  # pane without one is another client's once the launcher is gone. Look for
  # the launcher before asking tmux.
  defp ours(%{generation: generation, launcher: launcher}) do
    marked = ~S(#{==:) <> @mark <> "," <> generation <> "}"

    if ProcessIdentity.gone?(launcher),
      do: ~S(#{&&:) <> marked <> ~S(,#{!=:#{pane_dead_status}#{pane_dead_signal},}}),
      else: marked
  end

  # Neither command in this probe runs an after hook. Only the whole receipt
  # from the same daemon confirms the state.
  defp confirmed?(program, state, expected, receipt, deadline) do
    %{pane: pane, daemon_witness: witness} = program
    condition = matches(witness, state, expected)
    probe = Command.render(Server.probe_command({:literal, receipt}))
    command = Command.new("if-shell", ["-F", "-t", pane.id, condition, probe])
    reply = receipt <> "\n"

    match?({:ok, %{stdout: ^reply, stderr: ""}}, native(program, command, deadline)) and
      Capabilities.same_daemon?(witness)
  end

  def input(program, kind, value, deadline) do
    %{pane: pane, generation: generation} = program

    with {:ok, command} <-
           Action.command(kind, pane, value, [], pane.server_instance, :one_shot),
         {:ok, _} <-
           guard(program, live(program, generation), [command], deadline, :input) do
      :ok
    end
  end

  def capture(program, deadline) do
    state = ~S(#{pane_dead}:) <> ours(program)
    witness = Command.new("display-message", ["-p", "-t", program.pane.id, state])

    case native(program, witness, deadline) do
      {:ok, %{stdout: "1:1\n"}} ->
        screen(program, dead(program), deadline)

      # The launcher is about to exit, or tmux has yet to read its last output
      # or its status.
      {:ok, %{stdout: "0:1\n"}} ->
        Process.sleep(min(@poll_ms, Deadline.remaining(deadline)))
        capture(program, deadline)

      {:ok, _} ->
        failure(:program_pane_unavailable, :capture, :no_write)

      {:error, _} = error ->
        error
    end
  end

  def capture_current(program, deadline) do
    case screen(program, live(program, program.generation), deadline) do
      {:error, %Error{kind: :program_pane_unavailable}} -> capture(program, deadline)
      outcome -> outcome
    end
  end

  defp screen(%{pane: pane, generation: generation} = program, condition, deadline) do
    options = [join_lines: true, max_bytes: @screen_limit]
    counters = ~S(#{history_size}:#{history_collected}:) <> @mark
    receipt = Command.new("display-message", ["-p", "-t", pane.id, @accepted <> counters])
    limit = @screen_limit + 128

    with {:ok, command} <-
           Action.command(:capture, pane, nil, options, pane.server_instance, :one_shot),
         guarded = guarded_command(pane, condition, [command, receipt]),
         {:ok, output} <- response(program, guarded, deadline, :capture, limit),
         # The last line is the receipt. A program can print one like it before.
         [_, screen, retained, discarded, mark] <-
           Regex.run(
             ~r/\A(.*)#{@accepted}([0-9]{1,20}):([0-9]{1,20}):([\w-]*)\n\z/s,
             output
           ),
         true <- byte_size(screen) <= @screen_limit do
      if mark == generation,
        do:
          {:ok, screen,
           %{retained: String.to_integer(retained), discarded: String.to_integer(discarded)}},
        else: failure(:program_pane_unavailable, :capture, :observed)
    else
      {:error, _} = error -> error
      _ -> failure(:program_screen_unavailable, :capture, :observed)
    end
  end

  # Every pane without a mark looks like this one but for its command.
  defp unmarked(pending),
    do: ~S(#{&&:) <> live(pending, "") <> "," <> launched(pending.channel) <> "}"

  defp live(%{pane: pane, launcher: launcher, daemon_witness: witness}, generation),
    do: matches(witness, @pane_state, "#{pane.id}:#{launcher}:0:#{generation}")

  defp dead(%{pane: pane, generation: generation, daemon_witness: witness}),
    do: matches(witness, @pane_state, "#{pane.id}::1:#{generation}")

  defp either(left, right), do: ~S(#{||:) <> left <> "," <> right <> "}"

  defp matches(witness, state, expected) do
    ~S(#{==:#{pid}:#{start_time}:) <> state <> ",#{witness.pid}:#{witness.started}:#{expected}}"
  end

  defp guard(program, condition, commands, deadline, phase) do
    command = guarded_command(program.pane, condition, commands ++ [receipt()])

    with {:ok, output} <- response(program, command, deadline, phase, 256) do
      if @accepted in String.split(output, "\n"),
        do: {:ok, output},
        else: failure(:invalid_reply, phase, :observed)
    end
  end

  # Put the action first. if-shell runs no after hook, so nothing comes between
  # the condition and the action. A hook of the user can hold the client after
  # each later command while another client replaces the pane.
  defp guarded_command(pane, condition, commands) do
    body = Enum.map_join(commands, " ; ", &Command.render/1)
    Command.new("if-shell", ["-F", "-t", pane.id, condition, body])
  end

  # It names no target, because the pane can be gone by then.
  defp receipt, do: Command.new("display-message", ["-p", @accepted])

  defp response(program, command, deadline, phase, limit) do
    case native(program, command, deadline, limit) do
      {:ok, %{stdout: ""}} -> failure(:program_pane_unavailable, phase, :no_write)
      {:ok, %{stdout: output}} -> {:ok, output}
      {:error, _} = error -> error
    end
  end

  defp native(program, command, deadline, limit \\ 256) do
    cond do
      Deadline.remaining(deadline) == 0 ->
        failure(:program_timeout, :command, :no_write)

      not Capabilities.same_daemon?(program.daemon_witness) ->
        failure(:stale_server, :command, :no_write)

      true ->
        Server.run(program.server, command,
          deadline: deadline,
          max_stdout_bytes: limit,
          max_stderr_bytes: 256,
          max_total_bytes: limit + 256
        )
    end
  end

  defp failure(kind, phase, certainty, details \\ %{}),
    do: {:error, %Error{kind: kind, phase: phase, certainty: certainty, details: details}}
end

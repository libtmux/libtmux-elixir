defmodule LibTmuxWorkspace do
  @moduledoc """
  Creates sessions and their windows on a named tmux server. Planning reads the
  server. Applying compares the plan's bindings again before creating a session.
  It never renames or replaces an existing window to make a plan fit.

  tmux runs its configured read hooks. For daemon-wide read-only behavior,
  use side-effect-free read hooks and leave the native command names unaliased.

  Each journal entry names an acknowledged tmux command, skipped work, an observed
  command failure or an unknown outcome. A command acknowledgement does not prove
  that the program it launched exited successfully.
  """

  alias LibTmux.{Codec, Command, Deadline, Error, Format, Server, Snapshot}
  alias LibTmuxWorkspace.{Manifest, Plan}
  @ids ~S"#{session_id} #{window_index} #{window_id} #{pane_id} #{pane_pid}"
  # Matches the wire value from Server.probe_command(:daemon_identity).
  @identity ~S"#{pid} #{start_time}"
  @refusal "changed"
  @session_metadata ~S"#{session_id}" <>
                      "\t" <>
                      Enum.map_join(
                        ~w(session_name LIBTMUX_WORKSPACE_OWNER LIBTMUX_WORKSPACE_DIGEST),
                        "\t",
                        &Format.field/1
                      )
  # A live name containing a delimiter cannot match a valid manifest name.
  @shape ~S"#{session_id}/#{s|[^A-Za-z0-9_-]|!|:session_name}/#{session_attached}/#{s|[^0-9a-f]|!|:LIBTMUX_WORKSPACE_OWNER}/#{W:#{window_index}:#{window_id}:#{s|[^A-Za-z0-9_-]|!|:window_name}:#{window_linked}:#{P:#{pane_id}:#{pane_pid}.}|}"

  @doc "Loads and validates a version 1 JSON document."
  @spec load(binary()) :: {:ok, Manifest.t()} | {:error, Error.t()}
  defdelegate load(bytes), to: Manifest

  @doc """
  Loads and validates a version 1 JSON manifest from a regular file.

  Accepts absolute and relative paths and up to 128 KiB of JSON. On success,
  returns `{:ok, manifest, digest}` with the 32-byte SHA-256 of the exact file
  contents, including whitespace. File access failures return
  `:workspace_file_unavailable`. JSON and workspace validation errors follow
  `load/1`. Loading reads the file and checks its working directories.
  """
  @spec load_file(Path.t()) :: {:ok, Manifest.t(), binary()} | {:error, Error.t()}
  defdelegate load_file(path), to: Manifest

  @doc "Observes a named socket and records an exact binding or absence for each desired session."
  @spec plan(Server.t(), Manifest.t(), keyword()) :: {:ok, Plan.t()} | {:error, Error.t()}
  def plan(server, manifest, options \\ []) do
    deadline = deadline(options)

    with :ok <- socket(server),
         :ok <- check_commands(server, manifest),
         {:ok, directories} <- directory_bindings(manifest.sessions),
         {:ok, observed} <- observe(server, manifest.sessions, deadline) do
      {:ok, Plan.build(manifest, observed, directories)}
    end
  end

  @doc """
  Applies a plan under one deadline. Failure returns the entries already recorded.
  If a creation has an unknown outcome, inspect the server before issuing further commands.
  """
  @spec apply(Server.t(), Plan.t(), keyword()) :: {:ok, list()} | {:error, Error.t(), list()}
  def apply(server, %Plan{} = plan, options \\ []) do
    deadline = deadline(options)

    desired = Enum.map(plan.sessions, & &1.desired)

    with :ok <- socket(server),
         {:ok, current} <- directory_bindings(desired),
         :ok <- match_directories(plan.directories, current),
         {:ok, observed} <- observe(server, desired, deadline),
         :ok <- unchanged(plan, observed) do
      execute(server, plan, deadline)
    else
      {:error, error} -> {:error, error, skipped(plan.sessions)}
    end
  end

  defp execute(server, plan, deadline) do
    Enum.reduce_while(plan.sessions, {:ok, []}, fn step, {:ok, journal} ->
      with {:ok, observed} <- observe(server, [step.desired], deadline),
           :ok <- unchanged(%{plan | sessions: [step]}, observed) do
        case do_step(server, step, plan, deadline) do
          {:ok, rows} ->
            {:cont, {:ok, journal ++ rows}}

          {:error, error, rows} ->
            {:halt, {:error, error, journal ++ rows ++ following(plan, step)}}
        end
      else
        {:error, error} ->
          {:halt, {:error, error, journal ++ skipped([step]) ++ following(plan, step)}}
      end
    end)
  end

  defp do_step(_server, %{action: :keep} = step, _instance, _deadline), do: {:ok, skipped([step])}

  defp do_step(server, %{action: :create, desired: desired, digest: digest}, plan, deadline) do
    instance = plan.instance
    token = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
    [first | rest] = desired.windows

    command =
      conditional(
        nil,
        @identity,
        elem(instance, 4),
        new_session(desired.name, first, token, digest)
      )

    case create(server, command, desired.name, first, plan.directories, deadline) do
      {:ok, row} ->
        Enum.reduce_while(rest, {:ok, [row]}, fn win, {:ok, rows} ->
          prev = List.last(rows)
          expected = signature(desired.name, token, rows)
          target = row.session_id <> ":"

          command =
            conditional(target, @shape, expected, new_window(row.session_id, prev.index + 1, win))

          case create(server, command, desired.name, win, plan.directories, deadline) do
            {:ok, added} ->
              {:cont, {:ok, rows ++ [added]}}

            {:error, error, failed} ->
              {:halt, {:error, error, rows ++ [failed | later(rest, win, desired.name)]}}
          end
        end)
        |> add_receipt(desired.name, token, instance)

      {:error, error, failed} ->
        {:error, error, [failed | Enum.map(rest, &entry(desired.name, &1.name, :skipped))]}
    end
  end

  defp add_receipt({:ok, rows}, name, token, instance),
    do: {:ok, receipt(rows, name, token, instance)}

  defp add_receipt({:error, error, rows}, name, token, instance),
    do: {:error, error, receipt(rows, name, token, instance)}

  defp receipt(rows, name, token, instance) do
    [first | rest] = rows
    known = Enum.take_while(rows, &(&1.outcome == :acknowledged))

    if Enum.any?(rows, &(&1.outcome == :unknown)) do
      rows
    else
      [
        %{
          first
          | undo: %{
              instance: instance,
              session: first.session_id,
              name: name,
              token: token,
              windows: known
            }
        }
        | rest
      ]
    end
  end

  @doc """
  Returns journal entries for reporting command outcomes and exact object IDs.

  The returned entries omit the private receipts used by `compensate/3`.
  Keep the original journal when you need to compensate the operation.
  """
  @spec public_journal([map()]) :: [map()]
  def public_journal(journal), do: Enum.map(journal, &Map.delete(&1, :undo))

  @doc """
  Compensates recorded creations in reverse order. tmux checks the session's random
  ownership marker, name, complete window and pane bindings, and zero attached clients
  before removing it. A changed or unknown tree stays on the server.
  """
  @spec compensate(Server.t(), list(), keyword()) :: {:ok, list()} | {:error, Error.t(), list()}
  def compensate(server, journal, options \\ []) do
    deadline = deadline(options)

    with :ok <- socket(server), {:ok, instance} <- identity(server, deadline) do
      for(%{undo: undo} <- Enum.reverse(journal), is_map(undo), do: undo)
      |> Enum.reduce_while({:ok, []}, fn proof, {:ok, results} ->
        expected = signature(proof.name, proof.token, proof.windows)
        target = proof.session <> ":"

        if proof.instance == instance and Regex.match?(~r/\A\$[0-9]+\z/, proof.session) do
          command =
            conditional(
              target,
              @identity <> "/" <> @shape,
              elem(instance, 4) <> "/" <> expected,
              Command.new("kill-session", ["-t", proof.session])
            )

          case run(server, command, deadline) do
            {:ok, ""} ->
              {:cont, {:ok, results ++ [entry(proof.name, nil, :acknowledged)]}}

            {:ok, @refusal} ->
              {:cont, {:ok, results ++ [entry(proof.name, nil, :skipped)]}}

            {:ok, _unexpected} ->
              error = %Error{
                kind: :invalid_compensation_reply,
                phase: :command,
                certainty: :unknown
              }

              {:halt, {:error, error, results ++ [entry(proof.name, nil, :unknown)]}}

            {:error, error} ->
              {:halt, {:error, error, results ++ [entry(proof.name, nil, classification(error))]}}
          end
        else
          {:halt, {:error, changed(), results}}
        end
      end)
    else
      {:error, error} -> {:error, error, []}
    end
  end

  defp create(server, command, name, win, directories, deadline) do
    result =
      with {:ok, current} <- directory_id(win.cwd),
           :ok <- match_directories(Map.take(directories, [win.cwd]), %{win.cwd => current}),
           do: run(server, command, deadline)

    case result do
      {:ok, @refusal} -> {:error, changed(), entry(name, win.name, :skipped)}
      {:error, error} -> {:error, error, entry(name, win.name, classification(error))}
      {:ok, text} -> creation_receipt(name, win.name, text)
    end
  end

  defp creation_receipt(name, window_name, text) do
    case Regex.run(~r/\A(\$\d+) (\d+) (@\d+) (%\d+) (\d+)\z/, text) do
      [_, session, index, window, pane, pid] ->
        {:ok,
         %{
           session: name,
           window: window_name,
           outcome: :acknowledged,
           session_id: session,
           index: String.to_integer(index),
           window_id: window,
           pane_id: pane,
           pane_pid: pid,
           undo: nil
         }}

      _ ->
        error = %Error{kind: :invalid_creation_reply, phase: :command, certainty: :unknown}
        {:error, error, entry(name, window_name, :unknown)}
    end
  end

  defp entry(session, window, outcome), do: %{session: session, window: window, outcome: outcome}
  defp classification(%Error{kind: :command_error}), do: :failed
  defp classification(%Error{certainty: :no_write}), do: :skipped
  defp classification(_), do: :unknown

  defp skipped(steps),
    do:
      for(
        step <- steps,
        win <- step.desired.windows,
        do: entry(step.desired.name, win.name, :skipped)
      )

  defp following(plan, step),
    do: plan.sessions |> Enum.drop_while(&(&1 != step)) |> Enum.drop(1) |> skipped()

  defp later(wins, win, name),
    do:
      wins
      |> Enum.drop_while(&(&1 != win))
      |> Enum.drop(1)
      |> Enum.map(&entry(name, &1.name, :skipped))

  defp signature(name, token, [first | _] = rows) do
    windows =
      Enum.map_join(rows, fn w ->
        "#{w.index}:#{w.window_id}:#{w.window}:0:#{w.pane_id}:#{w.pane_pid}.|"
      end)

    "#{first.session_id}/#{name}/0/#{token}/#{windows}"
  end

  defp new_session(name, win, owner, digest),
    do:
      Command.new("new-session", [
        "-d",
        "-E",
        "-P",
        "-F",
        @ids,
        "-s",
        name,
        "-n",
        win.name,
        "-e",
        "LIBTMUX_WORKSPACE_OWNER=" <> owner,
        "-e",
        "LIBTMUX_WORKSPACE_DIGEST=" <> digest | launch(win)
      ])

  defp new_window(session, index, win),
    do:
      Command.new("new-window", [
        "-d",
        "-P",
        "-F",
        @ids,
        "-t",
        "#{session}:#{index}",
        "-n",
        win.name | launch(win)
      ])

  defp launch(win) do
    vars = win.env |> Enum.sort() |> Enum.map(fn {k, v} -> k <> "=" <> v end)
    ["-c", Format.literal(win.cwd), "--", "/usr/bin/env", "--" | vars ++ win.argv]
  end

  defp equal_format(field, expected),
    do: ~S"#{==:" <> field <> "," <> Format.literal(expected) <> "}"

  defp conditional(target, field, expected, command) do
    args = [
      "-F",
      equal_format(field, expected),
      Command.render(command),
      Command.render(Server.probe_command({:literal, @refusal}))
    ]

    Command.new("if-shell", if(target, do: ["-t", target | args], else: args))
  end

  defp check_commands(server, manifest) do
    token = String.duplicate("f", 32)
    digest = String.duplicate("f", 64)

    commands =
      for session <- manifest.sessions, {win, i} <- Enum.with_index(session.windows) do
        if i == 0 do
          conditional(
            nil,
            @identity,
            "9999999999 9999999999",
            new_session(session.name, win, token, digest)
          )
        else
          prior =
            for {item, idx} <- session.windows |> Enum.take(i) |> Enum.with_index(),
                do: %{
                  index: idx + 2_147_483_648,
                  session_id: "$9999999999",
                  window_id: "@9999999999",
                  window: item.name,
                  pane_id: "%9999999999",
                  pane_pid: "9999999999"
                }

          conditional(
            "$9999999999:",
            @shape,
            signature(session.name, token, prior),
            new_window("$9999999999", 2_147_483_648, win)
          )
        end
      end

    Enum.reduce_while(commands, :ok, fn cmd, :ok ->
      case Server.prepare_command(server, cmd) do
        {:ok, _} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  rescue
    err in ArgumentError ->
      {:error,
       %Error{
         kind: :invalid_workspace,
         phase: :validation,
         certainty: :no_write,
         details: %{reason: Exception.message(err)}
       }}
  end

  defp unchanged(plan, observed) do
    case Enum.find(
           plan.sessions,
           &(&1.action == :conflict or &1.binding !== observed.sessions[&1.desired.name])
         ) do
      nil when plan.instance == observed.instance -> :ok
      _ -> {:error, changed()}
    end
  end

  defp directory_bindings(sessions) do
    dirs = for session <- sessions, win <- session.windows, uniq: true, do: win.cwd

    Enum.reduce_while(dirs, {:ok, %{}}, fn path, {:ok, acc} ->
      case directory_id(path) do
        {:ok, id} -> {:cont, {:ok, Map.put(acc, path, id)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp directory_id(path) do
    case File.stat(path) do
      {:ok, %{type: :directory} = stat} ->
        {:ok, {stat.major_device, stat.minor_device, stat.inode}}

      _ ->
        {:error, directory_changed(path)}
    end
  end

  defp match_directories(expected, observed) do
    case Enum.find(expected, fn {path, id} -> observed[path] != id end) do
      nil -> :ok
      {path, _} -> {:error, directory_changed(path)}
    end
  end

  defp directory_changed(path), do: %{changed() | path: [:cwd], details: %{directory: path}}

  defp changed, do: %Error{kind: :workspace_changed, phase: :validation, certainty: :no_write}

  defp observe(server, desired, deadline) do
    names = MapSet.new(desired, & &1.name)

    with {:ok, before} <- identity(server, deadline),
         {:ok, metadata} <- session_metadata(server, names, deadline),
         {:ok, sessions} <- session_bindings(server, names, metadata, deadline),
         {:ok, after_id} <- identity(server, deadline) do
      if before == after_id,
        do: {:ok, %{instance: before, sessions: sessions}},
        else: {:error, changed()}
    end
  end

  defp session_metadata(server, names, deadline) do
    alternatives = names |> Enum.map_join("|", &Regex.escape/1) |> Format.literal()
    filter = ~S"#{m/r:^(" <> alternatives <> ~S")$,#{session_name}}"

    with {:ok, rows} <-
           read(server, "list-sessions", ["-f", filter, "-F", @session_metadata], deadline) do
      rows
      |> :binary.split("\n", [:global, :trim])
      |> Enum.reduce_while({:ok, %{}}, fn row, {:ok, acc} ->
        with [id, name, owner, digest] <- :binary.split(row, "\t", [:global]),
             {:ok, name} <- decode_metadata(name),
             true <- MapSet.member?(names, name) and not Map.has_key?(acc, name),
             {:ok, owner} <- decode_metadata(owner),
             {:ok, digest} <- decode_metadata(digest) do
          {:cont, {:ok, Map.put(acc, name, %{id: id, owner: owner, digest: digest})}}
        else
          {:error, _} = error -> {:halt, error}
          _ -> {:halt, {:error, changed()}}
        end
      end)
    end
  end

  defp decode_metadata(field),
    do: Codec.decode_field(field <> "\n", :bytes, encoding: :escaped_v1)

  defp session_bindings(_server, _names, metadata, _deadline) when map_size(metadata) == 0,
    do: {:ok, %{}}

  defp session_bindings(server, names, metadata, deadline) do
    with {:ok, snapshot} <- Server.snapshot(server, deadline: deadline) do
      matches =
        for session <- Snapshot.sessions(snapshot),
            MapSet.member?(names, session.name),
            into: %{} do
          {session.name, session.id}
        end

      if matches == Map.new(metadata, fn {name, session} -> {name, session.id} end) do
        bindings =
          Map.new(metadata, fn {name, session} ->
            {name, Map.put(session, :windows, window_bindings(snapshot, session.id))}
          end)

        {:ok, bindings}
      else
        {:error, changed()}
      end
    end
  end

  defp window_bindings(snapshot, session_id) do
    snapshot
    |> Snapshot.related(:session, session_id, :window_links)
    |> Enum.sort_by(& &1.index)
    |> Enum.map(fn link ->
      window = Snapshot.related(snapshot, :window_link, link.id, :window)

      panes =
        snapshot
        |> Snapshot.related(:window, window.id, :panes)
        |> Enum.map(&{&1.id, &1.pid, &1.dead})
        |> Enum.sort()

      %{name: window.name, id: window.id, index: link.index, panes: panes}
    end)
  end

  defp identity(server, deadline) do
    with {:ok, pid_time} <- run(server, Server.probe_command(:daemon_identity), deadline),
         {:ok, stat} <- File.stat(server.socket) do
      {:ok, {server.socket, stat.major_device, stat.minor_device, stat.inode, pid_time}}
    else
      {:error, %Error{} = error} -> {:error, error}
      {:error, _} -> {:error, changed()}
    end
  end

  defp deadline(options) do
    options = Keyword.validate!(options, timeout: 15_000)
    Deadline.new(options[:timeout])
  end

  defp socket(%Server{socket: "/" <> _}), do: :ok

  defp socket(_),
    do:
      {:error, %Error{kind: :explicit_socket_required, phase: :validation, certainty: :no_write}}

  defp read(server, name, args, deadline), do: run(server, Command.new(name, args), deadline)

  defp run(server, command, deadline) do
    with {:ok, %{stdout: bytes}} <-
           Server.run(server, command, deadline: deadline, max_stdout_bytes: 65_536) do
      {:ok, String.trim_trailing(bytes, "\n")}
    end
  end
end

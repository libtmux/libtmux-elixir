defmodule LibTmux.Capabilities do
  @moduledoc """
  Named tmux primitive requirements on an observed daemon.

  Obtain a report with `LibTmux.Server.capabilities/2` or
  `LibTmux.Control.capabilities/2`. Decisions describe native tmux primitives;
  they do not advertise an implemented Elixir Program API. A release outside
  the [known releases](capabilities.html#known-releases) refuses discovery, so
  a new tmux release needs a library update. For unknown feature IDs,
  `status/2` and `require/2` return an explicit error; `supports?/2` returns
  `false`.

  Reports are captured data. Pure checks perform no I/O and grant no mutation
  authority. Editing a report cannot change the registry or another report.
  A later operation still needs its own identity and capability checks.

  One-shot reports put the cleanup decision for a borrowed control client in
  `:borrowed_control` and the timely pane-exit check in `:pane_exit_reporting`.
  An established control epoch leaves both fields `nil`. On Linux daemons
  before tmux 3.6, `:pane_exit_reporting` inspects the executable's ELF
  `DT_NEEDED` entries for `libutempter`.
  See the [managed control guide](managed-control.html#borrowed-servers).

  Server discovery requires the native, unaliased `list-commands` bootstrap
  throughout the call, without concurrent administrative changes. Control
  discovery inherits the connection's host qualification for hooks and aliases.
  """

  alias LibTmux.{Codec, Command, Control, Deadline, Elf, Error, ProcessIdentity, Server}
  alias LibTmux.Control.{Qualification, Request}

  @registry_path Path.expand("../../priv/tmux/capabilities.json", __DIR__)
  @support_path Path.expand("../../priv/tmux/support.json", __DIR__)
  @external_resource @registry_path
  @external_resource @support_path
  @registry JSON.decode!(File.read!(@registry_path))
  @minimum JSON.decode!(File.read!(@support_path))["tmux_minimum"]
  @entries Map.new(@registry["features"], &{&1["id"], &1})
  @profiles @registry["profiles"]
  @claims @registry["claims"]
  @capability_claims Map.new(@claims["capabilities"], &{&1["id"], &1})
  @pane_exit_since "3.6"

  @enforce_keys [:daemon_version, :server_instance, :source, :features]
  defstruct [
    :daemon_version,
    :server_instance,
    :source,
    :epoch,
    :features,
    :native_commands,
    :daemon_witness,
    :borrowed_control,
    :pane_exit_reporting
  ]

  @typedoc "A native primitive decision, independent of whether the library exposes that operation."
  @type decision :: %{
          id: String.t(),
          since: String.t(),
          scope: :tmux_primitive,
          handling: :refuse,
          source: String.t(),
          summary: String.t(),
          commands: [map()],
          state: :supported | :unsupported | :unknown,
          supported: boolean()
        }
  @typedoc "Whether a borrowed control client can retire safely, with the evidence for that decision."
  @type borrowed_control :: %{
          state: :qualified | :unverified,
          since: String.t(),
          evidence:
            :upstream_release
            | :verified_backport
            | :backport_required
            | :digest_mismatch
            | :unreadable_executable
        }

  @typedoc "Whether the daemon reliably reports retained pane exits without waiting for another child."
  @type pane_exit_reporting :: %{
          state: :qualified | :unverified,
          since: String.t(),
          evidence:
            :upstream_release
            | :unlinked_build
            | :utempter_linked
            | :static_executable
            | :unreadable_executable
        }

  @typedoc "Captured daemon evidence; a one-shot report does not pin the descriptor's future connections."
  @type t :: %__MODULE__{
          daemon_version: String.t(),
          server_instance: String.t(),
          source: :one_shot | :control,
          epoch: reference() | nil,
          features: %{String.t() => decision()},
          native_commands: %{String.t() => native_command()} | nil,
          borrowed_control: borrowed_control() | nil,
          pane_exit_reporting: pane_exit_reporting() | nil,
          daemon_witness: daemon_witness() | nil
        }

  @typedoc "Canonical name, alias and usage advertised by the answering daemon."
  @type native_command :: %{name: String.t(), alias: String.t() | nil, usage: String.t()}

  @typedoc "The answering daemon's native PID and start time, bound to its OS incarnation."
  @type daemon_witness :: %{
          pid: pos_integer(),
          started: pos_integer(),
          instance: String.t(),
          start_ticks: pos_integer()
        }

  @typedoc "One observation budget, default 1000 ms, and optional one-shot native command evidence."
  @type option :: {:timeout, 1..600_000} | {:native_commands, boolean()}

  @doc """
  Looks up a canonical command in an observed native inventory.

  Request `native_commands: true` with `LibTmux.Server.capabilities/2`. The
  usage records flags advertised by that daemon. It does not establish when
  a flag appeared or qualify the behavior of a command.
  """
  @spec command(t(), String.t()) :: {:ok, native_command()} | {:error, Error.t()}
  def command(%__MODULE__{native_commands: nil}, _name),
    do: failure(:native_commands_unobserved, :one_shot_inventory_required, :no_write)

  def command(%__MODULE__{native_commands: inventory}, name) do
    case Map.fetch(inventory, name) do
      {:ok, command} -> {:ok, command}
      :error -> failure(:unknown_native_command, :command_unadvertised, :no_write)
    end
  end

  @doc "Returns one registry decision without I/O; unknown IDs return an error."
  @spec status(t(), String.t()) :: {:ok, decision()} | {:error, Error.t()}
  def status(%__MODULE__{daemon_version: version}, id) do
    case Map.fetch(@entries, id) do
      {:ok, entry} -> {:ok, decision(entry, version)}
      :error -> failure(:unknown_feature, :unknown_feature, :no_write)
    end
  end

  @doc "Returns whether the observed release supports a named primitive; unknown IDs return false."
  @spec supports?(t(), String.t()) :: boolean()
  def supports?(%__MODULE__{} = report, id),
    do: match?({:ok, %{supported: true}}, status(report, id))

  @doc "Returns the supported decision or a no-write refusal, without refreshing daemon evidence."
  @spec require(t(), String.t()) :: {:ok, decision()} | {:error, Error.t()}
  def require(%__MODULE__{} = report, id) do
    case status(report, id) do
      {:ok, %{supported: true} = decision} ->
        {:ok, decision}

      {:ok, decision} ->
        {:error,
         %Error{
           kind: :unsupported_feature,
           phase: :capabilities,
           certainty: :no_write,
           path: [:feature],
           details: %{id: decision.id, required: decision.since, observed: report.daemon_version}
         }}

      error ->
        error
    end
  end

  @doc false
  @spec from_observation(String.t(), map()) :: {:ok, t()} | {:error, Error.t()}
  def from_observation(
        version,
        %{server_instance: instance, source: source, epoch: epoch} = context
      )
      when is_binary(instance) and byte_size(instance) in 1..256 and
             source in [:one_shot, :control] do
    with {:ok, _release} <- profile(version) do
      {:ok,
       %__MODULE__{
         daemon_version: version,
         server_instance: instance,
         source: source,
         epoch: epoch,
         features: Map.new(@entries, fn {id, entry} -> {id, decision(entry, version)} end),
         native_commands: context[:native_commands],
         daemon_witness: context[:daemon_witness],
         borrowed_control: context[:borrowed_control],
         pane_exit_reporting: context[:pane_exit_reporting]
       }}
    end
  end

  @doc false
  @spec observe(Server.t() | Control.t(), [option()]) ::
          {:ok, t()} | {:error, Error.t() | LibTmux.Control.ExecutionError.t()}
  def observe(connection, options) do
    options = Keyword.validate!(options, timeout: 1000, native_commands: false)
    timeout = options[:timeout]

    unless is_integer(timeout) and timeout in 1..600_000 and
             is_boolean(options[:native_commands]) and
             length(options) == map_size(Map.new(options)),
           do:
             raise(
               ArgumentError,
               "capability timeout must be 1..600000ms and native_commands must be a boolean without duplicate options"
             )

    observe_deadline(connection, Deadline.new(timeout), options[:native_commands])
  end

  @doc false
  @spec observe_deadline(Server.t() | Control.t(), Deadline.t(), boolean()) ::
          {:ok, t()} | {:error, Error.t() | LibTmux.Control.ExecutionError.t()}
  def observe_deadline(%Server{} = server, %Deadline{} = deadline, native_commands?) do
    with {:ok, first} <- probe(server, deadline),
         {:ok, release} <- profile(first.version),
         {:ok, identity} <- ProcessIdentity.observe(first.pid),
         decision <-
           Qualification.assess(
             fixed_release?(release),
             first.pid,
             server.control_backport_sha256,
             deadline
           ),
         {:ok, pane_exit} <- assess_pane_exit(release, "/proc/#{first.pid}/exe", deadline),
         {:ok, commands} <- inventory(server, first, deadline, native_commands?),
         {:ok, second} <- probe(server, deadline),
         {:ok, after_instance} <- ProcessIdentity.read(first.pid) do
      if first == second and identity.instance == after_instance do
        finish(
          first.version,
          %{
            server_instance: identity.instance,
            source: :one_shot,
            epoch: nil,
            native_commands: commands,
            daemon_witness: Map.put(identity, :started, first.started),
            borrowed_control: decision,
            pane_exit_reporting: pane_exit
          },
          deadline
        )
      else
        failure(:stale_server, :daemon_changed, :observed)
      end
    end
  end

  def observe_deadline(%Control{}, %Deadline{}, true),
    do: failure(:unsupported_transport, :one_shot_inventory_required, :no_write)

  def observe_deadline(%Control{} = control, %Deadline{} = deadline, false) do
    with {:ok, before} <- ready(control),
         {:ok, result} <- Control.execute_deadline(control, Request.field("version"), deadline),
         {:ok, version} <- control_version(result),
         {:ok, after_status} <- ready(control) do
      if Map.take(before, [:epoch, :generation, :instance]) ==
           Map.take(after_status, [:epoch, :generation, :instance]) do
        finish(
          version,
          %{
            server_instance: before.instance,
            source: :control,
            epoch: before.epoch
          },
          deadline
        )
      else
        failure(:stale_connection, :epoch_changed, :no_write)
      end
    end
  end

  @doc false
  @spec same_daemon?(daemon_witness()) :: boolean()
  def same_daemon?(%{pid: pid, instance: instance}),
    do: ProcessIdentity.read(pid) == {:ok, instance}

  # A failed read proves nothing, so this is not the opposite of `same_daemon?/1`.
  @doc false
  @spec daemon_gone?(daemon_witness()) :: boolean()
  def daemon_gone?(%{pid: pid, instance: instance}) do
    case ProcessIdentity.read(pid) do
      {:ok, current} -> current != instance
      {:error, _} -> ProcessIdentity.gone?(pid)
    end
  end

  defp finish(version, context, deadline) do
    if Deadline.remaining(deadline) > 0,
      do: from_observation(version, context),
      else: failure(:timeout, :observation_deadline, :observed)
  end

  defp ready(control) do
    case Control.status(control) do
      {:ok, %{phase: :ready} = status} -> {:ok, status}
      {:ok, _status} -> failure(:stale_connection, :not_ready, :no_write)
      error -> error
    end
  end

  defp control_version(%{outcome: :completed, lines: [field]}) do
    Codec.decode_field(field <> "\n", :bytes, encoding: :escaped_v1)
  end

  defp control_version(result),
    do:
      {:error,
       %Error{
         kind: :capability_observation_failed,
         phase: :capabilities,
         details: %{result: result}
       }}

  defp probe(server, deadline) do
    nonce = :erlang.unique_integer([:positive, :monotonic]) |> Integer.to_string(16)
    marker = "libtmux-cap-#{System.pid()}-#{nonce}-"

    command =
      Command.new("list-commands", [
        "-F",
        marker <> ~S"#{pid},#{start_time},#{version}",
        "list-sessions"
      ])

    case Server.run(server, command,
           deadline: deadline,
           max_stdout_bytes: 256,
           max_stderr_bytes: 256,
           max_total_bytes: 512,
           max_chunks: 16
         ) do
      {:ok, %{stdout: stdout, stderr: "", exit_status: 0, cleanup: :retired} = result} ->
        case parse_probe(stdout, marker) do
          {:ok, _} = observed ->
            observed

          {:error, error} ->
            {:error, %{error | details: Map.put(error.details, :command_result, result)}}
        end

      {:error, _} = error ->
        error

      {:ok, result} ->
        {:error,
         %Error{
           kind: :invalid_capability_reply,
           phase: :capabilities,
           certainty: :observed,
           details: %{reason: :unexpected_reply, command_result: result}
         }}
    end
  end

  defp parse_probe(stdout, marker) do
    with true <- String.starts_with?(stdout, marker),
         rest <- binary_part(stdout, byte_size(marker), byte_size(stdout) - byte_size(marker)),
         [_, pid, started, version] <-
           Regex.run(~r/\A([1-9][0-9]{0,9}),([1-9][0-9]{0,18}),([a-zA-Z0-9.-]{1,32})\n\z/, rest),
         pid <- String.to_integer(pid),
         started <- String.to_integer(started),
         true <- pid <= 2_147_483_647 and started <= 9_223_372_036_854_775_807 do
      {:ok, %{pid: pid, started: started, version: version}}
    else
      _ -> failure(:invalid_capability_reply, :malformed_reply, :observed)
    end
  end

  defp inventory(_server, _identity, _deadline, false), do: {:ok, nil}

  defp inventory(server, identity, deadline, true) do
    format =
      ~S(#{pid},#{start_time},#{version}|#{command_list_name}|#{command_list_alias}|#{command_list_usage})

    command = Command.new("list-commands", ["-F", format])

    with {:ok, %{stdout: stdout, stderr: "", exit_status: 0, cleanup: :retired}} <-
           Server.run(server, command,
             deadline: deadline,
             max_stdout_bytes: 65_536,
             max_stderr_bytes: 256,
             max_total_bytes: 65_792
           ) do
      parse_inventory(stdout, "#{identity.pid},#{identity.started},#{identity.version}")
    else
      {:error, _} = error -> error
      {:ok, _} -> failure(:invalid_capability_reply, :unexpected_inventory_reply, :observed)
    end
  end

  defp parse_inventory(stdout, witness) do
    case stdout |> :binary.split("\n", [:global]) |> Enum.reverse() do
      ["" | rows] when length(rows) in 1..256 ->
        Enum.reduce_while(rows, {:ok, %{}}, fn row, {:ok, commands} ->
          with [^witness, name, alternate, usage] <- String.split(row, "|", parts: 4),
               true <- native_name?(name) and (alternate == "" or native_name?(alternate)),
               true <- byte_size(usage) <= 512 and String.printable?(usage),
               false <- Map.has_key?(commands, name) do
            command = %{name: name, alias: if(alternate != "", do: alternate), usage: usage}
            {:cont, {:ok, Map.put(commands, name, command)}}
          else
            _ -> {:halt, failure(:invalid_capability_reply, :invalid_inventory_row, :observed)}
          end
        end)

      _ ->
        failure(:invalid_capability_reply, :invalid_inventory_framing, :observed)
    end
  end

  defp native_name?(name), do: Regex.match?(~r/\A[a-z][a-z0-9-]{0,63}\z/, name)

  defp decision(entry, version) do
    state =
      with {:ok, actual} <- profile(version),
           {:ok, required} <- release(entry["since"]) do
        if actual >= required, do: :supported, else: :unsupported
      else
        _ -> :unknown
      end

    %{
      id: entry["id"],
      since: entry["since"],
      scope: :tmux_primitive,
      handling: :refuse,
      source: entry["source"],
      summary: entry["summary"],
      commands: entry["commands"],
      state: state,
      supported: state == :supported
    }
  end

  # The release gate of the borrowed-control claim, before any backport check.
  @doc false
  @spec fixed_release?(tuple()) :: boolean()
  def fixed_release?(release) do
    {:ok, first_fixed} = release(Qualification.since())
    release >= first_fixed
  end

  @doc false
  @spec assess_pane_exit(tuple(), Path.t(), Deadline.t()) ::
          {:ok, pane_exit_reporting()} | {:error, Error.t()}
  def assess_pane_exit(release, exe_path, deadline) do
    {:ok, first_fixed} = release(@pane_exit_since)

    if release >= first_fixed do
      {:ok, %{state: :qualified, since: @pane_exit_since, evidence: :upstream_release}}
    else
      case Elf.needed_libraries(exe_path, deadline) do
        {:ok, libs} ->
          evidence =
            if Enum.any?(libs, &utempter_needed?/1),
              do: :utempter_linked,
              else: :unlinked_build

          state = if evidence == :unlinked_build, do: :qualified, else: :unverified
          {:ok, %{state: state, since: @pane_exit_since, evidence: evidence}}

        {:error, :static_elf} ->
          {:ok, %{state: :unverified, since: @pane_exit_since, evidence: :static_executable}}

        {:error, :timeout} ->
          failure(:timeout, :observation_deadline, :observed)

        {:error, _reason} ->
          {:ok, %{state: :unverified, since: @pane_exit_since, evidence: :unreadable_executable}}
      end
    end
  end

  @doc false
  @spec parse_release(String.t()) :: {:ok, tuple()} | :error
  def parse_release(version), do: release(version)

  # The published claim a release gate reads its first release from.
  @doc false
  @spec claim(String.t()) :: map()
  def claim(id), do: Map.fetch!(@capability_claims, id)

  # The root `capabilities.json`, as `scripts/generate_capabilities.exs` writes it.
  @doc false
  @spec manifest() :: map()
  def manifest do
    %{
      "schema" => "libtmux-capabilities/1",
      "port" => "elixir",
      "floor" => %{"minimum" => @minimum},
      "capabilities" => Enum.map(@claims["capabilities"], &published/1),
      "workarounds" => @claims["workarounds"]
    }
  end

  # A claim names its commands, the primitives whose commands it needs, or
  # both. Each command is published once, with every flag named for it.
  defp published(%{"primitives" => ids} = claim) do
    own =
      for command <- Map.get(claim, "commands", []), do: {command["command"], command["flags"]}

    needed =
      for id <- ids, command <- Map.fetch!(@entries, id)["commands"] do
        {command["name"], command["flags"]}
      end

    commands =
      Enum.reduce(own ++ needed, [], fn {name, flags}, merged ->
        {_, seen} = List.keyfind(merged, name, 0, {name, []})
        List.keystore(merged, name, 0, {name, Enum.uniq(seen ++ flags)})
      end)

    claim
    |> Map.delete("primitives")
    |> Map.put(
      "commands",
      for({name, flags} <- commands, do: %{"command" => name, "flags" => flags})
    )
  end

  defp published(claim), do: claim

  defp utempter_needed?(entry) do
    name = Path.basename(entry)
    name == "libutempter.so" or String.starts_with?(name, "libutempter.so.")
  end

  defp profile(version) do
    with {:ok, actual} <- release(version),
         {:ok, minimum} <- release(@minimum),
         true <- actual >= minimum and Map.has_key?(@profiles, version) do
      {:ok, actual}
    else
      _ ->
        observed = if is_binary(version) and byte_size(version) <= 32, do: version, else: :invalid

        {:error,
         %Error{
           kind: :unsupported_version,
           phase: :capabilities,
           certainty: :observed,
           details: %{
             reason: :unknown_or_unsupported_profile,
             observed: observed,
             minimum: @minimum
           }
         }}
    end
  end

  defp release(version) when is_binary(version) and byte_size(version) in 1..32 do
    cond do
      match = Regex.run(~r/\A([0-9]+)\.([0-9]+)([a-z]?)\z/, version) ->
        [_, major, minor, letter] = match
        patch = if letter == "", do: 0, else: :binary.first(letter) - ?a + 1
        {:ok, {String.to_integer(major), String.to_integer(minor), 2, 0, patch}}

      match = Regex.run(~r/\A([0-9]+)\.([0-9]+)-rc([0-9]*)\z/, version) ->
        [_, major, minor, candidate] = match
        candidate = if candidate == "", do: 0, else: String.to_integer(candidate)
        {:ok, {String.to_integer(major), String.to_integer(minor), 1, candidate, 0}}

      match = Regex.run(~r/\Anext-([0-9]+)\.([0-9]+)\z/, version) ->
        [_, major, minor] = match
        {:ok, {String.to_integer(major), String.to_integer(minor), 0, 0, 0}}

      true ->
        :error
    end
  end

  defp release(_version), do: :error

  defp failure(kind, reason, certainty),
    do:
      {:error,
       %Error{kind: kind, phase: :capabilities, certainty: certainty, details: %{reason: reason}}}
end

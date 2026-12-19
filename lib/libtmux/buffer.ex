defmodule LibTmux.Buffer do
  @moduledoc """
  Binary-safe tmux paste buffer operations for payloads larger than 995 bytes.

  `LibTmux.Pane.send_text/4` is bounded by tmux's command argument limit.
  `set/3` stages arbitrary bytes (including NUL and invalid UTF-8) in a
  private mode-`0700` temporary directory as a mode-`0600` file, loads it with
  `load-buffer`, and deletes the staging directory immediately afterward.
  `get/2` returns bounded raw bytes from `show-buffer`. `paste/3` verifies the
  target pane's server incarnation before calling `paste-buffer`.

  ## Examples

  ```elixir
  alias LibTmux.{Buffer, Server}

  Server.with_owned(fn server ->
    payload = String.duplicate("line\n", 500)
    :ok = Buffer.set!(server, payload, name: "clip")
    ^payload = Buffer.get!(server, name: "clip")
    :ok = Buffer.delete!(server, name: "clip")
  end)
  ```
  """

  alias LibTmux.{
    Codec,
    Command,
    Deadline,
    Error,
    Format,
    Options,
    Pane,
    ProcessIdentity,
    Ref,
    Server
  }

  alias LibTmux.Capture.Row
  alias LibTmux.Server.Probe

  @default_max_bytes 1_048_576
  @hard_max_bytes 16_777_216
  @name_pattern ~r/\A[A-Za-z0-9_.:@][A-Za-z0-9_.:@-]{0,127}\z/

  @enforce_keys [:name, :size]
  defstruct [:name, :size]

  @typedoc "Metadata for one tmux paste buffer returned by `list/2`."
  @type t :: %__MODULE__{name: String.t(), size: non_neg_integer()}

  @typedoc "A validated tmux buffer name (1..128 bytes, no leading hyphen)."
  @type name :: String.t()

  @typedoc "Options for `set/3`."
  @type set_option ::
          {:name, name()} | {:max_bytes, 0..16_777_216} | {:timeout, 1..600_000}

  @typedoc "Options for `get/2`."
  @type get_option ::
          {:name, name()} | {:max_bytes, 0..16_777_216} | {:timeout, 1..600_000}

  @typedoc "Options for `paste/3`."
  @type paste_option ::
          {:name, name()}
          | {:delete | :bracketed | :replace_lf, boolean()}
          | {:session, LibTmux.Session.target()}
          | {:timeout, 1..600_000}

  @typedoc "Options for `delete/2`."
  @type delete_option :: {:name, name()} | {:timeout, 1..600_000}

  @typedoc "Options for `list/2`."
  @type list_option :: {:timeout, 1..600_000}

  @doc """
  Loads arbitrary non-empty bytes into a tmux paste buffer using a private `0600` file.

  Replaces the named buffer (`name:`), or creates tmux's default buffer when
  `:name` is omitted. Empty payloads (`""`) are rejected because tmux's
  `load-buffer` silently ignores 0-byte input. `max_bytes:` defaults to
  `1_048_576` (up to `16_777_216`).
  """
  @spec set(Server.t(), binary(), [set_option()]) :: :ok | {:error, Error.t()}
  def set(%Server{} = server, data, options \\ []) when is_binary(data) do
    with {:ok, options} <-
           validate(options, name: nil, max_bytes: @default_max_bytes, timeout: 5000),
         {:ok, name} <- validate_name(options[:name]),
         {:ok, max_bytes} <- validate_max_bytes(options[:max_bytes]),
         {:ok, timeout} <- Options.timeout(options[:timeout]),
         :ok <- check_payload_size(data, max_bytes) do
      load_via_temp_file(server, data, name, Deadline.new(timeout))
    end
  end

  @doc "Loads arbitrary bytes into a tmux paste buffer or raises `LibTmux.Error`."
  @spec set!(Server.t(), binary(), [set_option()]) :: :ok
  def set!(%Server{} = server, data, options \\ []),
    do: unwrap(set(server, data, options))

  @doc """
  Reads bounded raw bytes from a tmux paste buffer (`show-buffer`).

  Returns `{:error, %LibTmux.Error{kind: :resource_limit}}` when the buffer
  exceeds `max_bytes:` (default `1_048_576`, up to `16_777_216`).
  """
  @spec get(Server.t(), [get_option()]) :: {:ok, binary()} | {:error, Error.t()}
  def get(%Server{} = server, options \\ []) do
    with {:ok, options} <-
           validate(options, name: nil, max_bytes: @default_max_bytes, timeout: 5000),
         {:ok, name} <- validate_name(options[:name]),
         {:ok, max_bytes} <- validate_max_bytes(options[:max_bytes]),
         {:ok, timeout} <- Options.timeout(options[:timeout]) do
      args = name_flags(name)
      command = Command.new("show-buffer", args)

      case Server.run(server, command,
             deadline: Deadline.new(timeout),
             max_stdout_bytes: max_bytes
           ) do
        {:ok, %{stdout: bytes}} -> {:ok, bytes}
        {:error, _} = error -> error
      end
    end
  end

  @doc "Reads bounded raw bytes from a tmux paste buffer or raises `LibTmux.Error`."
  @spec get!(Server.t(), [get_option()]) :: binary()
  def get!(%Server{} = server, options \\ []), do: unwrap(get(server, options))

  @doc """
  Pastes a tmux buffer into an exact pane after verifying server incarnation.

  Accepts a `LibTmux.Ref` or captured `LibTmux.Pane`. Options: `name:`,
  `delete:` (delete buffer after paste, default `false`), `bracketed:` (wrap
  with bracketed-paste escapes, default `false`), `replace_lf:` (convert LF to
  CR, default `false` — passes `-r` when `false`), `session:`, and `timeout:`
  (default `5000`).

  `set/3` and `get/2` are binary-safe, while tmux `paste-buffer` passes pasted
  bytes through `utf8_stravisx(..., VIS_SAFE|VIS_NOSLASH)` and may transform
  unsafe control bytes.
  """
  @spec paste(Server.t(), Pane.target(), [paste_option()]) :: :ok | {:error, Error.t()}
  def paste(%Server{} = server, target, options \\ []) do
    defaults = [
      name: nil,
      delete: false,
      bracketed: false,
      replace_lf: false,
      session: nil,
      timeout: 5000
    ]

    with {:ok, options} <- validate(options, defaults),
         {:ok, %Ref{entity: :pane} = ref} <- Ref.coerce(target),
         {:ok, session_ref} <- coerce_session(options[:session], ref.server_instance),
         {:ok, name} <- validate_name(options[:name]),
         {:ok, timeout} <- Options.timeout(options[:timeout]),
         :ok <- validate_flags(options) do
      deadline = Deadline.new(timeout)

      with {:ok, _release, pid} <- Probe.profile(server, deadline),
           {:ok, instance} <- ProcessIdentity.read(pid),
           :ok <- Ref.validate(ref, instance) do
        pane_target =
          if session_ref, do: session_ref.id <> ":." <> ref.id, else: ref.id

        args =
          flag(options[:delete], "-d") ++
            flag(options[:bracketed], "-p") ++
            flag(!options[:replace_lf], "-r") ++
            name_flags(name) ++ ["-t", pane_target]

        case Server.run(server, Command.new("paste-buffer", args), deadline: deadline) do
          {:ok, _} -> :ok
          {:error, _} = error -> error
        end
      end
    else
      {:ok, %Ref{}} ->
        {:error,
         %Error{kind: :invalid_target, phase: :validation, certainty: :no_write, path: [:target]}}

      {:error, _} = error ->
        error
    end
  end

  @doc "Pastes a tmux buffer into an exact pane or raises `LibTmux.Error`."
  @spec paste!(Server.t(), Pane.target(), [paste_option()]) :: :ok
  def paste!(%Server{} = server, target, options \\ []),
    do: unwrap(paste(server, target, options))

  @doc "Deletes a named tmux paste buffer, or the most recent buffer if `:name` is omitted."
  @spec delete(Server.t(), [delete_option()]) :: :ok | {:error, Error.t()}
  def delete(%Server{} = server, options \\ []) do
    with {:ok, options} <- validate(options, name: nil, timeout: 5000),
         {:ok, name} <- validate_name(options[:name]),
         {:ok, timeout} <- Options.timeout(options[:timeout]) do
      command = Command.new("delete-buffer", name_flags(name))

      case Server.run(server, command, deadline: Deadline.new(timeout)) do
        {:ok, _} -> :ok
        {:error, _} = error -> error
      end
    end
  end

  @doc "Deletes a tmux paste buffer or raises `LibTmux.Error`."
  @spec delete!(Server.t(), [delete_option()]) :: :ok
  def delete!(%Server{} = server, options \\ []), do: unwrap(delete(server, options))

  @doc "Lists tmux paste buffers with their names and byte sizes."
  @spec list(Server.t(), [list_option()]) :: {:ok, [t()]} | {:error, Error.t()}
  def list(%Server{} = server, options \\ []) do
    with {:ok, options} <- validate(options, timeout: 5000),
         {:ok, timeout} <- Options.timeout(options[:timeout]) do
      format = Row.format(["buffer_name", "buffer_size"])
      command = Command.new("list-buffers", ["-F", format])

      case Server.run(server, command,
             deadline: Deadline.new(timeout),
             max_stdout_bytes: @default_max_bytes
           ) do
        {:ok, %{stdout: ""}} -> {:ok, []}
        {:ok, %{stdout: stdout}} -> parse_list(stdout)
        {:error, _} = error -> error
      end
    end
  end

  @doc "Lists tmux paste buffers or raises `LibTmux.Error`."
  @spec list!(Server.t(), [list_option()]) :: [t()]
  def list!(%Server{} = server, options \\ []), do: unwrap(list(server, options))

  defp load_via_temp_file(server, data, name, deadline) do
    case create_private_dir(5) do
      {:ok, dir} ->
        path = Path.join(dir, "payload")

        try do
          with :ok <- write_private_file(path, data),
               {:ok, command} <- load_buffer_command(name, path) do
            case Server.run(server, command, deadline: deadline) do
              {:ok, _} -> :ok
              {:error, _} = error -> error
            end
          else
            {:error, %Error{} = error} ->
              {:error, error}

            {:error, reason} ->
              file_error(reason)
          end
        after
          File.rm_rf(dir)
        end

      {:error, reason} ->
        file_error(reason)
    end
  end

  defp create_private_dir(0), do: {:error, :eexist}

  defp create_private_dir(attempts) do
    token = 16 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    dir = Path.join(System.tmp_dir!(), "ltx-buf-#{token}")

    case File.mkdir(dir) do
      :ok ->
        case File.chmod(dir, 0o700) do
          :ok ->
            {:ok, dir}

          {:error, reason} ->
            File.rm_rf(dir)
            {:error, reason}
        end

      {:error, :eexist} ->
        create_private_dir(attempts - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp write_private_file(path, data) do
    case :file.open(path, [:write, :raw, :binary, :exclusive]) do
      {:ok, io} ->
        try do
          with :ok <- File.chmod(path, 0o600),
               :ok <- :file.write(io, data) do
            :ok
          end
        after
          :file.close(io)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp load_buffer_command(name, path) do
    literal_path = Format.literal(path)
    {:ok, Command.new("load-buffer", name_flags(name) ++ ["--", literal_path])}
  rescue
    error in ArgumentError ->
      Options.invalid([:buffer, :file], Exception.message(error))
  end

  defp file_error(reason) do
    {:error,
     %Error{
       kind: :launch_failed,
       phase: :validation,
       certainty: :no_write,
       path: [:buffer, :file],
       details: %{reason: reason}
     }}
  end

  defp parse_list(stdout) do
    unless :binary.last(stdout) == 10 do
      {:error, %Error{kind: :invalid_reply, phase: :parse, certainty: :observed}}
    else
      lines =
        stdout
        |> binary_part(0, byte_size(stdout) - 1)
        |> :binary.split("\n", [:global])

      Enum.reduce_while(lines, {:ok, []}, fn line, {:ok, acc} ->
        with {:ok, [name, size_text]} <-
               Row.decode(line <> "\n", 2, max_bytes: @default_max_bytes),
             {:ok, size} <- Codec.decode_field(size_text <> "\n", :integer, min: 0) do
          {:cont, {:ok, [%__MODULE__{name: name, size: size} | acc]}}
        else
          _ ->
            {:halt, {:error, %Error{kind: :invalid_reply, phase: :parse, certainty: :observed}}}
        end
      end)
      |> case do
        {:ok, items} -> {:ok, Enum.reverse(items)}
        error -> error
      end
    end
  end

  defp validate(options, defaults) do
    case Options.unique_validate(options, defaults) do
      {:ok, validated} ->
        {:ok, validated}

      {:error, :invalid_options} ->
        Options.invalid([:options], "invalid or duplicate buffer options")
    end
  end

  defp validate_name(nil), do: {:ok, nil}

  defp validate_name(name) when is_binary(name) do
    if Regex.match?(@name_pattern, name),
      do: {:ok, name},
      else:
        Options.invalid(
          [:options, :name],
          "expected a valid buffer name (1..128 bytes, no leading hyphen)"
        )
  end

  defp validate_name(_name),
    do: Options.invalid([:options, :name], "expected a binary buffer name or nil")

  defp validate_max_bytes(value) when is_integer(value) and value in 0..@hard_max_bytes,
    do: {:ok, value}

  defp validate_max_bytes(_value),
    do: Options.invalid([:options, :max_bytes], "expected an integer in 0..#{@hard_max_bytes}")

  defp check_payload_size(<<>>, _max_bytes),
    do: Options.invalid([:data], "tmux load-buffer ignores empty payloads")

  defp check_payload_size(data, max_bytes) when byte_size(data) <= max_bytes, do: :ok

  defp check_payload_size(_data, _max_bytes),
    do:
      {:error,
       %Error{kind: :resource_limit, phase: :validation, certainty: :no_write, path: [:buffer]}}

  defp coerce_session(nil, _instance), do: {:ok, nil}

  defp coerce_session(session, instance) do
    with {:ok, %Ref{entity: :session} = ref} <- Ref.coerce(session),
         :ok <- Ref.validate(ref, instance) do
      {:ok, ref}
    else
      {:ok, %Ref{}} ->
        {:error,
         %Error{
           kind: :invalid_target,
           phase: :validation,
           certainty: :no_write,
           path: [:options, :session]
         }}

      error ->
        error
    end
  end

  defp validate_flags(options) do
    Enum.reduce_while([:delete, :bracketed, :replace_lf], :ok, fn key, :ok ->
      if is_boolean(options[key]),
        do: {:cont, :ok},
        else: {:halt, Options.invalid([:options, key], "expected true or false")}
    end)
  end

  defp name_flags(nil), do: []
  defp name_flags(name), do: ["-b", name]

  defp flag(true, flag), do: [flag]
  defp flag(false, _flag), do: []

  defp unwrap(:ok), do: :ok
  defp unwrap({:ok, value}), do: value
  defp unwrap({:error, error}), do: raise(error)
end

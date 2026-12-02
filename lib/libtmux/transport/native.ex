defmodule LibTmux.Transport.Native do
  @moduledoc """
  Finds the Linux I/O helper built with libtmux.
  """

  import Bitwise, only: [band: 2]

  alias LibTmux.Error

  @doc """
  Returns the path to the helper for the installed libtmux application.

  Use this path at build time to copy or embed the exact helper built for
  a Linux escript.
  """
  @spec executable() :: Path.t()
  def executable, do: Path.join([to_string(:code.lib_dir(:libtmux)), "ebin", "libtmux_io"])

  @doc false
  def executable(nil), do: executable()

  def executable(path) do
    if absolute_path?(path),
      do: path,
      else: raise(ArgumentError, "native helper path must be absolute and NUL-free")
  end

  @doc false
  def helper_spec(nil), do: {:ok, nil}

  def helper_spec({:embedded, bytes} = helper) when is_binary(bytes) and byte_size(bytes) > 0,
    do: {:ok, helper}

  def helper_spec(path) do
    if absolute_path?(path) do
      case File.stat(path) do
        {:ok, %File.Stat{type: :regular, mode: mode}} when band(mode, 0o111) != 0 ->
          {:ok, path}

        {:ok, _other} ->
          {:error, "native helper must be a regular executable file"}

        {:error, reason} ->
          {:error, "cannot read native helper file: #{:file.format_error(reason)}"}
      end
    else
      {:error, "expected an absolute NUL-free path or nonempty embedded helper bytes"}
    end
  end

  @doc false
  def stage_helper({:embedded, bytes}, directory) do
    path = Path.join(directory, "libtmux_io")

    with :ok <- File.write(path, bytes, [:binary, :exclusive]),
         :ok <- File.chmod(path, 0o700) do
      {:ok, path}
    else
      {:error, reason} ->
        {:error,
         %Error{
           kind: :launch_failed,
           phase: :spawn,
           certainty: :no_write,
           details: %{reason: reason, stage: :stage_native_helper}
         }}
    end
  end

  def stage_helper(helper, _directory), do: {:ok, helper}

  defp absolute_path?(path),
    do:
      is_binary(path) and Path.type(path) == :absolute and :binary.match(path, <<0>>) == :nomatch

  @doc false
  def encode_string(value), do: <<byte_size(value)::16, value::binary>>
end

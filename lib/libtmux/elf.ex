defmodule LibTmux.Elf do
  @moduledoc false
  # Pure-Elixir, bounded ELF DT_NEEDED reader for checking whether a Linux tmux
  # executable links libutempter. Uses pread so the whole binary is never read.

  alias LibTmux.Deadline

  @pt_load 1
  @pt_dynamic 2
  @pt_interp 3
  @dt_null 0
  @dt_needed 1
  @dt_strtab 5
  @dt_strsz 10
  @max_phnum 256
  @max_dyn_entries 512
  @max_strtab_bytes 262_144
  @max_off_t 0x7FFF_FFFF_FFFF_FFFF

  @type error :: :unreadable | :invalid_elf | :static_elf | :timeout

  @spec needed_libraries(Path.t(), Deadline.t()) :: {:ok, [String.t()]} | {:error, error()}
  def needed_libraries(path, %Deadline{} = deadline) when is_binary(path) do
    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, file} ->
        try do
          read_needed(file, deadline)
        after
          :file.close(file)
        end

      {:error, _reason} ->
        {:error, :unreadable}
    end
  end

  defp read_needed(file, deadline) do
    with {:ok, ident} <- pread(file, 0, 16, deadline),
         {:ok, class, endian} <- parse_ident(ident),
         {:ok, header} <- parse_header(file, class, endian, deadline),
         {:ok, segments} <- parse_phdrs(file, header, class, endian, deadline),
         :ok <- require_interp(segments),
         {:ok, dynamic} <- find_dynamic(segments),
         {:ok, entries} <- parse_dynamic(file, dynamic, class, endian, deadline),
         {:ok, libs} <- resolve_needed(file, segments, entries, deadline) do
      {:ok, libs}
    end
  end

  defp pread(file, offset, size, deadline)
       when is_integer(offset) and offset >= 0 and is_integer(size) and size >= 0 do
    cond do
      offset + size > @max_off_t ->
        {:error, :invalid_elf}

      Deadline.remaining(deadline) <= 0 ->
        {:error, :timeout}

      true ->
        case :file.pread(file, offset, size) do
          {:ok, bytes} when byte_size(bytes) == size -> {:ok, bytes}
          {:ok, _short} -> {:error, :invalid_elf}
          :eof -> {:error, :invalid_elf}
          {:error, _reason} -> {:error, :unreadable}
        end
    end
  end

  defp pread(_file, _offset, _size, _deadline), do: {:error, :invalid_elf}

  defp parse_ident(<<0x7F, "ELF", class, data, _version, _rest::binary-size(9)>>) do
    with {:ok, bits} <- elf_class(class),
         {:ok, endian} <- elf_endian(data) do
      {:ok, bits, endian}
    end
  end

  defp parse_ident(_bytes), do: {:error, :invalid_elf}

  defp elf_class(1), do: {:ok, :elf32}
  defp elf_class(2), do: {:ok, :elf64}
  defp elf_class(_other), do: {:error, :invalid_elf}

  defp elf_endian(1), do: {:ok, :little}
  defp elf_endian(2), do: {:ok, :big}
  defp elf_endian(_other), do: {:error, :invalid_elf}

  defp parse_header(file, :elf64, :little, deadline) do
    with {:ok,
          <<_::binary-size(16), phoff::little-64, _::binary-size(12), ehsize::little-16,
            phentsize::little-16, phnum::little-16, _::binary-size(6)>>} <-
           pread(file, 16, 48, deadline),
         true <- ehsize >= 64 and phentsize >= 56 and phnum in 1..@max_phnum do
      {:ok, %{phoff: phoff, phentsize: phentsize, phnum: phnum}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_elf}
    end
  end

  defp parse_header(file, :elf64, :big, deadline) do
    with {:ok,
          <<_::binary-size(16), phoff::big-64, _::binary-size(12), ehsize::big-16,
            phentsize::big-16, phnum::big-16, _::binary-size(6)>>} <-
           pread(file, 16, 48, deadline),
         true <- ehsize >= 64 and phentsize >= 56 and phnum in 1..@max_phnum do
      {:ok, %{phoff: phoff, phentsize: phentsize, phnum: phnum}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_elf}
    end
  end

  defp parse_header(file, :elf32, :little, deadline) do
    with {:ok,
          <<_::binary-size(12), phoff::little-32, _::binary-size(8), ehsize::little-16,
            phentsize::little-16, phnum::little-16, _::binary-size(6)>>} <-
           pread(file, 16, 36, deadline),
         true <- ehsize >= 52 and phentsize >= 32 and phnum in 1..@max_phnum do
      {:ok, %{phoff: phoff, phentsize: phentsize, phnum: phnum}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_elf}
    end
  end

  defp parse_header(file, :elf32, :big, deadline) do
    with {:ok,
          <<_::binary-size(12), phoff::big-32, _::binary-size(8), ehsize::big-16,
            phentsize::big-16, phnum::big-16, _::binary-size(6)>>} <-
           pread(file, 16, 36, deadline),
         true <- ehsize >= 52 and phentsize >= 32 and phnum in 1..@max_phnum do
      {:ok, %{phoff: phoff, phentsize: phentsize, phnum: phnum}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_elf}
    end
  end

  defp parse_phdrs(file, %{phoff: phoff, phentsize: size, phnum: count}, class, endian, deadline) do
    total = size * count

    with true <- total <= @max_phnum * 256,
         {:ok, table} <- pread(file, phoff, total, deadline) do
      segments =
        for index <- 0..(count - 1) do
          entry = binary_part(table, index * size, size)
          parse_phdr(entry, class, endian)
        end

      {:ok, segments}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_elf}
    end
  end

  defp parse_phdr(
         <<type::little-32, _flags::little-32, offset::little-64, vaddr::little-64,
           _paddr::little-64, filesz::little-64, _rest::binary>>,
         :elf64,
         :little
       ),
       do: %{type: type, offset: offset, vaddr: vaddr, filesz: filesz}

  defp parse_phdr(
         <<type::big-32, _flags::big-32, offset::big-64, vaddr::big-64, _paddr::big-64,
           filesz::big-64, _rest::binary>>,
         :elf64,
         :big
       ),
       do: %{type: type, offset: offset, vaddr: vaddr, filesz: filesz}

  defp parse_phdr(
         <<type::little-32, offset::little-32, vaddr::little-32, _paddr::little-32,
           filesz::little-32, _rest::binary>>,
         :elf32,
         :little
       ),
       do: %{type: type, offset: offset, vaddr: vaddr, filesz: filesz}

  defp parse_phdr(
         <<type::big-32, offset::big-32, vaddr::big-32, _paddr::big-32, filesz::big-32,
           _rest::binary>>,
         :elf32,
         :big
       ),
       do: %{type: type, offset: offset, vaddr: vaddr, filesz: filesz}

  # Static and static-PIE binaries omit PT_INTERP. A static-PIE executable can
  # still carry PT_DYNAMIC (for relocations) with zero DT_NEEDED entries, so
  # absence of PT_INTERP classifies it as static rather than unlinked.
  defp require_interp(segments) do
    if Enum.any?(segments, &(&1.type == @pt_interp)), do: :ok, else: {:error, :static_elf}
  end

  defp find_dynamic(segments) do
    case Enum.find(segments, &(&1.type == @pt_dynamic)) do
      nil -> {:error, :static_elf}
      segment -> {:ok, segment}
    end
  end

  defp parse_dynamic(file, %{offset: offset, filesz: filesz}, class, endian, deadline) do
    entry_size = if class == :elf64, do: 16, else: 8
    count = div(filesz, entry_size)

    if filesz == 0 or rem(filesz, entry_size) != 0 do
      {:error, :invalid_elf}
    else
      read_bytes = min(count, @max_dyn_entries) * entry_size

      with {:ok, bytes} <- pread(file, offset, read_bytes, deadline) do
        collect_dynamic(bytes, class, endian, %{needed: [], strtab: nil, strsz: nil})
      end
    end
  end

  defp collect_dynamic(<<>>, _class, _endian, _acc), do: {:error, :invalid_elf}

  defp collect_dynamic(bytes, class, endian, acc) do
    {tag, value, rest} = take_dyn(bytes, class, endian)

    case tag do
      @dt_null -> {:ok, %{acc | needed: Enum.reverse(acc.needed)}}
      @dt_needed -> collect_dynamic(rest, class, endian, %{acc | needed: [value | acc.needed]})
      @dt_strtab -> collect_dynamic(rest, class, endian, %{acc | strtab: value})
      @dt_strsz -> collect_dynamic(rest, class, endian, %{acc | strsz: value})
      _other -> collect_dynamic(rest, class, endian, acc)
    end
  end

  defp take_dyn(<<tag::little-64, value::little-64, rest::binary>>, :elf64, :little),
    do: {tag, value, rest}

  defp take_dyn(<<tag::big-64, value::big-64, rest::binary>>, :elf64, :big),
    do: {tag, value, rest}

  defp take_dyn(<<tag::little-32, value::little-32, rest::binary>>, :elf32, :little),
    do: {tag, value, rest}

  defp take_dyn(<<tag::big-32, value::big-32, rest::binary>>, :elf32, :big),
    do: {tag, value, rest}

  defp resolve_needed(_file, _segments, %{needed: []}, _deadline), do: {:ok, []}

  defp resolve_needed(file, segments, %{needed: offsets, strtab: vaddr, strsz: size}, deadline)
       when is_integer(vaddr) and is_integer(size) and size > 0 and size <= @max_strtab_bytes do
    with {:ok, file_offset} <- vaddr_to_offset(segments, vaddr, size),
         {:ok, strtab} <- pread(file, file_offset, size, deadline) do
      extract_strings(strtab, offsets, [])
    end
  end

  defp resolve_needed(_file, _segments, _entries, _deadline), do: {:error, :invalid_elf}

  defp vaddr_to_offset(segments, vaddr, size) do
    segment =
      Enum.find(segments, fn seg ->
        seg.type == @pt_load and vaddr >= seg.vaddr and vaddr + size <= seg.vaddr + seg.filesz
      end)

    case segment do
      nil -> {:error, :invalid_elf}
      %{offset: offset, vaddr: base} -> {:ok, offset + (vaddr - base)}
    end
  end

  defp extract_strings(_strtab, [], acc), do: {:ok, Enum.reverse(acc)}

  defp extract_strings(strtab, [offset | rest], acc)
       when is_integer(offset) and offset >= 0 and offset < byte_size(strtab) do
    slice = binary_part(strtab, offset, byte_size(strtab) - offset)

    case :binary.split(slice, <<0>>) do
      [name, _tail] when byte_size(name) > 0 ->
        if String.valid?(name),
          do: extract_strings(strtab, rest, [name | acc]),
          else: {:error, :invalid_elf}

      _ ->
        {:error, :invalid_elf}
    end
  end

  defp extract_strings(_strtab, _offsets, _acc), do: {:error, :invalid_elf}
end

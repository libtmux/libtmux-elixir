defmodule LibTmux.ElfTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Deadline, Elf}

  @moduletag :tmp_dir

  test "reads DT_NEEDED entries from ELF64 little-endian binaries", %{tmp_dir: dir} do
    path = Path.join(dir, "elf64le")
    File.write!(path, build_elf(:elf64, :little, ["libc.so.6", "libutempter.so.0"]))

    assert {:ok, ["libc.so.6", "libutempter.so.0"]} =
             Elf.needed_libraries(path, Deadline.new(1000))
  end

  test "reads DT_NEEDED entries from ELF64 big-endian binaries", %{tmp_dir: dir} do
    path = Path.join(dir, "elf64be")
    File.write!(path, build_elf(:elf64, :big, ["libc.so.6", "libevent.so"]))
    assert {:ok, ["libc.so.6", "libevent.so"]} = Elf.needed_libraries(path, Deadline.new(1000))
  end

  test "reads DT_NEEDED entries from ELF32 little-endian binaries", %{tmp_dir: dir} do
    path = Path.join(dir, "elf32le")
    File.write!(path, build_elf(:elf32, :little, ["libutempter.so.0"]))
    assert {:ok, ["libutempter.so.0"]} = Elf.needed_libraries(path, Deadline.new(1000))
  end

  test "reads DT_NEEDED entries from ELF32 big-endian binaries", %{tmp_dir: dir} do
    path = Path.join(dir, "elf32be")
    File.write!(path, build_elf(:elf32, :big, ["libc.so.6"]))
    assert {:ok, ["libc.so.6"]} = Elf.needed_libraries(path, Deadline.new(1000))
  end

  test "reports static_elf when PT_DYNAMIC is absent", %{tmp_dir: dir} do
    path = Path.join(dir, "static")
    File.write!(path, build_static_elf(:elf64, :little))
    assert {:error, :static_elf} = Elf.needed_libraries(path, Deadline.new(1000))
  end

  test "reports static_elf for static-PIE binaries with PT_DYNAMIC but no PT_INTERP", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "static-pie")
    File.write!(path, build_elf(:elf64, :little, [], include_interp: false))
    assert {:error, :static_elf} = Elf.needed_libraries(path, Deadline.new(1000))

    if File.exists?("/sbin/ldconfig.real") do
      assert {:error, :static_elf} =
               Elf.needed_libraries("/sbin/ldconfig.real", Deadline.new(1000))
    end
  end

  test "rejects malformed dynamic sections, bounds violations, and non-UTF-8 names", %{
    tmp_dir: dir
  } do
    no_dt_null = Path.join(dir, "no-dt-null")
    File.write!(no_dt_null, build_elf(:elf64, :little, ["libc.so.6"], dt_null: false))
    assert {:error, :invalid_elf} = Elf.needed_libraries(no_dt_null, Deadline.new(1000))

    no_strsz = Path.join(dir, "no-strsz")
    File.write!(no_strsz, build_elf(:elf64, :little, ["libc.so.6"], include_strsz: false))
    assert {:error, :invalid_elf} = Elf.needed_libraries(no_strsz, Deadline.new(1000))

    bad_utf8 = Path.join(dir, "bad-utf8")
    File.write!(bad_utf8, build_elf(:elf64, :little, [<<0xFF, 0xFE>>]))
    assert {:error, :invalid_elf} = Elf.needed_libraries(bad_utf8, Deadline.new(1000))

    bad_vaddr = Path.join(dir, "bad-vaddr")
    File.write!(bad_vaddr, build_elf(:elf64, :little, ["libc.so.6"], strtab_vaddr: 0x900000))
    assert {:error, :invalid_elf} = Elf.needed_libraries(bad_vaddr, Deadline.new(1000))

    huge_strsz = Path.join(dir, "huge-strsz")
    File.write!(huge_strsz, build_elf(:elf64, :little, ["libc.so.6"], strsz_override: 300_000))
    assert {:error, :invalid_elf} = Elf.needed_libraries(huge_strsz, Deadline.new(1000))

    zero_phnum = Path.join(dir, "zero-phnum")
    File.write!(zero_phnum, build_ehdr(:elf64, :little, 64, 64, 56, 0))
    assert {:error, :invalid_elf} = Elf.needed_libraries(zero_phnum, Deadline.new(1000))

    huge_phoff = Path.join(dir, "huge-phoff")
    File.write!(huge_phoff, build_ehdr(:elf64, :little, 64, 0x8000_0000_0000_0000, 56, 1))
    assert {:error, :invalid_elf} = Elf.needed_libraries(huge_phoff, Deadline.new(1000))
  end

  test "rejects non-ELF, truncated, and missing files", %{tmp_dir: dir} do
    not_elf = Path.join(dir, "text")
    File.write!(not_elf, "not an elf binary at all")
    assert {:error, :invalid_elf} = Elf.needed_libraries(not_elf, Deadline.new(1000))

    truncated = Path.join(dir, "short")
    File.write!(truncated, <<0x7F, "ELF", 2, 1>>)
    assert {:error, :invalid_elf} = Elf.needed_libraries(truncated, Deadline.new(1000))

    assert {:error, :unreadable} =
             Elf.needed_libraries(Path.join(dir, "missing"), Deadline.new(1000))
  end

  test "respects an expired deadline", %{tmp_dir: dir} do
    path = Path.join(dir, "expired")
    File.write!(path, build_elf(:elf64, :little, ["libc.so.6"]))
    expired = %Deadline{expires_at: System.monotonic_time(:millisecond) - 1}
    assert {:error, :timeout} = Elf.needed_libraries(path, expired)
  end

  defp build_elf(class, endian, libs, opts \\ []) do
    include_interp? = Keyword.get(opts, :include_interp, true)
    dt_null? = Keyword.get(opts, :dt_null, true)
    include_strsz? = Keyword.get(opts, :include_strsz, true)
    strtab_vaddr = Keyword.get(opts, :strtab_vaddr, 0x400000)

    {ehsize, phentsize} =
      case class do
        :elf64 -> {64, 56}
        :elf32 -> {52, 32}
      end

    {strtab, offsets} = build_strtab(libs)
    strsz = Keyword.get(opts, :strsz_override, byte_size(strtab))

    dyn_entries =
      build_dyn_entries(class, endian, offsets, strtab_vaddr, strsz, dt_null?, include_strsz?)

    phoff = ehsize
    phnum = if include_interp?, do: 3, else: 2
    dyn_offset = phoff + phnum * phentsize
    dyn_size = byte_size(dyn_entries)
    strtab_offset = dyn_offset + dyn_size

    header = build_ehdr(class, endian, ehsize, phoff, phentsize, phnum)
    load = build_phdr(class, endian, 1, strtab_offset, 0x400000, byte_size(strtab))
    dynamic = build_phdr(class, endian, 2, dyn_offset, 0, dyn_size)
    interp = if include_interp?, do: build_phdr(class, endian, 3, 0, 0, 0), else: <<>>

    IO.iodata_to_binary([header, interp, load, dynamic, dyn_entries, strtab])
  end

  defp build_static_elf(class, endian) do
    {ehsize, phentsize} = if class == :elf64, do: {64, 56}, else: {52, 32}
    header = build_ehdr(class, endian, ehsize, ehsize, phentsize, 1)
    load = build_phdr(class, endian, 1, 0, 0x400000, ehsize + phentsize)
    IO.iodata_to_binary([header, load])
  end

  defp build_strtab(libs) do
    Enum.reduce(libs, {<<0>>, []}, fn name, {table, offsets} ->
      offset = byte_size(table)
      {table <> name <> <<0>>, [offset | offsets]}
    end)
    |> then(fn {table, offsets} -> {table, Enum.reverse(offsets)} end)
  end

  defp build_dyn_entries(
         class,
         endian,
         offsets,
         strtab_vaddr,
         strtab_size,
         dt_null?,
         include_strsz?
       ) do
    entries =
      [{5, strtab_vaddr}] ++
        if(include_strsz?, do: [{10, strtab_size}], else: []) ++
        Enum.map(offsets, &{1, &1}) ++
        if(dt_null?, do: [{0, 0}], else: [])

    entries
    |> Enum.map(fn {tag, val} -> encode_dyn(class, endian, tag, val) end)
    |> IO.iodata_to_binary()
  end

  defp encode_dyn(:elf64, :little, tag, val), do: <<tag::little-64, val::little-64>>
  defp encode_dyn(:elf64, :big, tag, val), do: <<tag::big-64, val::big-64>>
  defp encode_dyn(:elf32, :little, tag, val), do: <<tag::little-32, val::little-32>>
  defp encode_dyn(:elf32, :big, tag, val), do: <<tag::big-32, val::big-32>>

  defp build_ehdr(:elf64, :little, ehsize, phoff, phentsize, phnum) do
    <<0x7F, "ELF", 2, 1, 1, 0, 0, 0::56, 2::little-16, 183::little-16, 1::little-32, 0::little-64,
      phoff::little-64, 0::little-64, 0::little-32, ehsize::little-16, phentsize::little-16,
      phnum::little-16, 0::little-16, 0::little-16, 0::little-16>>
  end

  defp build_ehdr(:elf64, :big, ehsize, phoff, phentsize, phnum) do
    <<0x7F, "ELF", 2, 2, 1, 0, 0, 0::56, 2::big-16, 183::big-16, 1::big-32, 0::big-64,
      phoff::big-64, 0::big-64, 0::big-32, ehsize::big-16, phentsize::big-16, phnum::big-16,
      0::big-16, 0::big-16, 0::big-16>>
  end

  defp build_ehdr(:elf32, :little, ehsize, phoff, phentsize, phnum) do
    <<0x7F, "ELF", 1, 1, 1, 0, 0, 0::56, 2::little-16, 3::little-16, 1::little-32, 0::little-32,
      phoff::little-32, 0::little-32, 0::little-32, ehsize::little-16, phentsize::little-16,
      phnum::little-16, 0::little-16, 0::little-16, 0::little-16>>
  end

  defp build_ehdr(:elf32, :big, ehsize, phoff, phentsize, phnum) do
    <<0x7F, "ELF", 1, 2, 1, 0, 0, 0::56, 2::big-16, 3::big-16, 1::big-32, 0::big-32,
      phoff::big-32, 0::big-32, 0::big-32, ehsize::big-16, phentsize::big-16, phnum::big-16,
      0::big-16, 0::big-16, 0::big-16>>
  end

  defp build_phdr(:elf64, :little, type, offset, vaddr, filesz) do
    <<type::little-32, 4::little-32, offset::little-64, vaddr::little-64, vaddr::little-64,
      filesz::little-64, filesz::little-64, 1::little-64>>
  end

  defp build_phdr(:elf64, :big, type, offset, vaddr, filesz) do
    <<type::big-32, 4::big-32, offset::big-64, vaddr::big-64, vaddr::big-64, filesz::big-64,
      filesz::big-64, 1::big-64>>
  end

  defp build_phdr(:elf32, :little, type, offset, vaddr, filesz) do
    <<type::little-32, offset::little-32, vaddr::little-32, vaddr::little-32, filesz::little-32,
      filesz::little-32, 4::little-32, 1::little-32>>
  end

  defp build_phdr(:elf32, :big, type, offset, vaddr, filesz) do
    <<type::big-32, offset::big-32, vaddr::big-32, vaddr::big-32, filesz::big-32, filesz::big-32,
      4::big-32, 1::big-32>>
  end
end

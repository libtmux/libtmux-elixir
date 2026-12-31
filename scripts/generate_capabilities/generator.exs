defmodule LibTmux.CapabilitiesManifest do
  @moduledoc false

  # Members print in the order the shared contract lists them.
  @order ~w(schema port floor minimum capabilities workarounds id name summary since
            except releases handling error apis commands command flags)
  @stale "capability manifest is stale: capabilities.json differs from the registry. " <>
           "Run `mix run scripts/generate_capabilities.exs` and commit the result."

  def main(arguments) do
    path = Path.expand("../../capabilities.json", __DIR__)
    document = IO.iodata_to_binary([encode(LibTmux.Capabilities.manifest(), ""), "\n"])

    case arguments do
      [] -> File.write!(path, document)
      ["--check"] -> if File.read!(path) != document, do: raise(@stale)
      _ -> raise ArgumentError, "expected no arguments or --check"
    end
  end

  defp encode(map, indent) when is_map(map) do
    members =
      for key <- Enum.sort_by(Map.keys(map), &position/1) do
        [JSON.encode!(key), ": ", encode(map[key], indent <> "  ")]
      end

    block("{", members, "}", indent)
  end

  defp encode(list, indent) when is_list(list),
    do: block("[", Enum.map(list, &encode(&1, indent <> "  ")), "]", indent)

  defp encode(value, _indent), do: JSON.encode!(value)

  defp block(open, [], close, _indent), do: [open, close]

  defp block(open, members, close, indent) do
    inner = "\n" <> indent <> "  "
    [open, inner, Enum.intersperse(members, "," <> inner), "\n", indent, close]
  end

  defp position(key) do
    Enum.find_index(@order, &(&1 == key)) ||
      raise ArgumentError, "the manifest has no place for #{inspect(key)}"
  end
end

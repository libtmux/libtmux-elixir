defmodule LibTmuxWorkspace.ManifestTest do
  use ExUnit.Case, async: true
  alias LibTmuxWorkspace.Manifest

  defp document(windows),
    do: JSON.encode!(%{version: 1, sessions: [%{name: "work", windows: windows}]})

  test "loads literal arguments and reports paths before touching tmux" do
    window = %{
      "name" => "logs",
      "cwd" => "/",
      "argv" => ["/bin/echo", "$x;"],
      "env" => %{"X" => ""}
    }

    assert {:ok, doc} = Manifest.load(document([window]))
    assert hd(hd(doc.sessions).windows).argv == ["/bin/echo", "$x;"]

    for {bad, field} <- [
          {%{window | "name" => "a:b"}, "name"},
          {%{window | "argv" => [""]}, "argv"},
          {%{window | "cwd" => "relative"}, "cwd"},
          {%{window | "env" => %{"A=B" => "x"}}, "env"}
        ] do
      assert {:error, %{path: ["sessions", 0, "windows", 0, ^field], certainty: :no_write}} =
               Manifest.load(document([bad]))
    end

    assert {:error, %{path: ["sessions", 0, "windows", 1, "name"]}} =
             Manifest.load(document([window, window]))

    assert {:error, _} = Manifest.load(~s({"version":1,"version":1,"sessions":[]}))
    assert {:error, _} = Manifest.load(~s({"version":2,"sessions":[]}))
  end
end

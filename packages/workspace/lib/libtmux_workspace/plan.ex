defmodule LibTmuxWorkspace.Plan do
  @moduledoc """
  A plan binds each desired session name to its observed session, window and pane IDs
  or to an absent session. Applying it rechecks the same daemon and bindings.
  """

  alias LibTmuxWorkspace.Manifest
  @enforce_keys [:instance, :sessions, :directories]
  defstruct [:instance, :sessions, :directories]
  @type t :: %__MODULE__{instance: term(), sessions: [map()], directories: map()}

  @doc "Returns the proposed actions without exposing command arguments or environment values."
  @spec describe(t()) :: [map()]
  def describe(%__MODULE__{sessions: sessions}) do
    for %{desired: session, action: action, binding: binding} <- sessions do
      %{
        session: session.name,
        action: action,
        existing: binding && binding.id,
        windows: Enum.map(session.windows, & &1.name)
      }
    end
  end

  @doc false
  def build(%Manifest{} = manifest, observation, directories) do
    sessions =
      Enum.map(manifest.sessions, fn desired ->
        binding = Map.get(observation.sessions, desired.name)

        digest =
          :crypto.hash(:sha256, :erlang.term_to_binary(desired, [:deterministic]))
          |> Base.encode16(case: :lower)

        action =
          cond do
            is_nil(binding) -> :create
            converged?(binding, desired, digest) -> :keep
            true -> :conflict
          end

        %{action: action, desired: desired, binding: binding, digest: digest}
      end)

    %__MODULE__{instance: observation.instance, sessions: sessions, directories: directories}
  end

  defp converged?(binding, desired, digest) do
    is_binary(binding.owner) and Regex.match?(~r/\A[0-9a-f]{32}\z/, binding.owner) and
      binding.digest == digest and Enum.all?(binding.windows, &(length(&1.panes) == 1)) and
      Enum.map(binding.windows, & &1.name) == Enum.map(desired.windows, & &1.name)
  end
end

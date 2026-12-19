defmodule LibTmux.Client do
  @moduledoc "An immutable attached-client observation, keyed by validated client name."
  @enforce_keys [:id, :server_instance]
  defstruct [
    :id,
    :server_instance,
    session_id: :unloaded,
    pid: :unloaded,
    width: :unloaded,
    height: :unloaded,
    control_mode: :unloaded
  ]

  @typedoc "An attached client; a known absent height is distinct from unloaded or unavailable coverage."
  @type t :: %__MODULE__{
          id: String.t(),
          server_instance: String.t(),
          session_id: LibTmux.Schema.observed(String.t()),
          pid: LibTmux.Schema.observed(non_neg_integer()),
          width: LibTmux.Schema.observed(non_neg_integer()),
          height: LibTmux.Schema.observed(non_neg_integer() | nil),
          control_mode: LibTmux.Schema.observed(boolean())
        }
end

defmodule LibTmux.Capture.Common do
  @moduledoc false

  alias LibTmux.{Deadline, Error}

  @default_attempts 2
  @default_max_entities 1024
  @default_max_commands 512
  @default_max_bytes 8_388_608
  @default_max_response_bytes 65_536

  @spec merge_budget_options(keyword(), keyword()) :: keyword()
  def merge_budget_options(base, override) do
    if Keyword.has_key?(override, :deadline) and Keyword.has_key?(override, :timeout),
      do: raise(ArgumentError, "pass a deadline or timeout, not both")

    base =
      cond do
        Keyword.has_key?(override, :deadline) -> Keyword.delete(base, :timeout)
        Keyword.has_key?(override, :timeout) -> Keyword.delete(base, :deadline)
        true -> base
      end

    Keyword.merge(base, override)
  end

  @spec validate_budgets!(keyword()) :: keyword()
  def validate_budgets!(options) do
    if Keyword.has_key?(options, :deadline) and Keyword.has_key?(options, :timeout),
      do: raise(ArgumentError, "pass a deadline or timeout, not both")

    opts =
      Keyword.validate!(options, [
        :deadline,
        :timeout,
        attempts: @default_attempts,
        max_entities: @default_max_entities,
        max_commands: @default_max_commands,
        max_bytes: @default_max_bytes,
        max_response_bytes: @default_max_response_bytes
      ])

    if Keyword.has_key?(opts, :timeout) do
      timeout = Keyword.fetch!(opts, :timeout)

      unless is_integer(timeout) and timeout >= 0,
        do: raise(ArgumentError, "timeout must be a non-negative integer")
    end

    if Keyword.has_key?(opts, :deadline) do
      unless match?(%Deadline{}, Keyword.fetch!(opts, :deadline)),
        do: raise(ArgumentError, "deadline must be a %LibTmux.Deadline{}")
    end

    unless opts[:attempts] in 1..3 and
             Enum.all?([:max_entities, :max_commands, :max_bytes, :max_response_bytes], fn key ->
               is_integer(opts[key]) and opts[key] > 0
             end),
           do:
             raise(
               ArgumentError,
               "capture budgets must be positive integers; attempts must be 1..3"
             )

    opts
  end

  @spec retryable?(Error.t()) :: boolean()
  def retryable?(%Error{kind: kind})
      when kind in [
             :topology_changed,
             :inconsistent_snapshot,
             :conflicting_rows,
             :conflicting_link
           ],
      do: true

  def retryable?(%Error{kind: :command_error, details: %{code: :not_found}}), do: true
  def retryable?(_error), do: false

  @spec response_limit(map()) :: integer()
  def response_limit(state),
    do: min(state.options.max_bytes - state.bytes, state.options.max_response_bytes)
end

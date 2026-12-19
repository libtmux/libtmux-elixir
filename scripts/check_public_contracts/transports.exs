defmodule LibTmux.TransportSpecCheck do
  @moduledoc false

  # Maps public action functions (including LibTmux facade delegates) to the
  # LibTmux.Action kind they dispatch to, so @spec arg-1 transport types cannot
  # drift from LibTmux.Action runtime admission.
  @dispatch [
    {:new_session,
     [
       {LibTmux.Server, :new_session, 3},
       {LibTmux.Server, :new_session!, 3},
       {LibTmux, :new_session, 3},
       {LibTmux, :new_session!, 3}
     ]},
    {:new_window,
     [
       {LibTmux.Session, :new_window, 4},
       {LibTmux.Session, :new_window!, 4},
       {LibTmux, :new_window, 4},
       {LibTmux, :new_window!, 4}
     ]},
    {:split,
     [
       {LibTmux.Pane, :split, 3},
       {LibTmux.Pane, :split!, 3},
       {LibTmux, :split, 3},
       {LibTmux, :split!, 3}
     ]},
    {:rename_session, [{LibTmux.Session, :rename, 4}, {LibTmux.Session, :rename!, 4}]},
    {:rename_window, [{LibTmux.Window, :rename, 4}, {LibTmux.Window, :rename!, 4}]},
    {:resize_pane, [{LibTmux.Pane, :resize, 3}, {LibTmux.Pane, :resize!, 3}]},
    {:resize_window, [{LibTmux.Window, :resize, 3}, {LibTmux.Window, :resize!, 3}]},
    {:send_text,
     [
       {LibTmux.Pane, :send_text, 4},
       {LibTmux.Pane, :send_text!, 4},
       {LibTmux, :send_text, 4},
       {LibTmux, :send_text!, 4}
     ]},
    {:send_keys,
     [
       {LibTmux.Pane, :send_keys, 4},
       {LibTmux.Pane, :send_keys!, 4},
       {LibTmux, :send_keys, 4},
       {LibTmux, :send_keys!, 4}
     ]},
    {:select_window,
     [
       {LibTmux.Window, :select, 3},
       {LibTmux.Window, :select!, 3},
       {LibTmux, :select_window, 3},
       {LibTmux, :select_window!, 3}
     ]},
    {:select_layout,
     [
       {LibTmux.Window, :select_layout, 4},
       {LibTmux.Window, :select_layout!, 4},
       {LibTmux, :select_layout, 4},
       {LibTmux, :select_layout!, 4}
     ]},
    {:move_window,
     [
       {LibTmux.Window, :move, 5},
       {LibTmux.Window, :move!, 5},
       {LibTmux, :move_window, 5},
       {LibTmux, :move_window!, 5}
     ]},
    {:select_pane,
     [
       {LibTmux.Pane, :select, 3},
       {LibTmux.Pane, :select!, 3},
       {LibTmux, :select_pane, 3},
       {LibTmux, :select_pane!, 3}
     ]},
    {:swap_pane,
     [
       {LibTmux.Pane, :swap, 4},
       {LibTmux.Pane, :swap!, 4},
       {LibTmux, :swap_pane, 4},
       {LibTmux, :swap_pane!, 4}
     ]},
    {:capture,
     [
       {LibTmux.Pane, :capture, 3},
       {LibTmux.Pane, :capture!, 3},
       {LibTmux, :capture, 3},
       {LibTmux, :capture!, 3}
     ]},
    {:wait_for_text,
     [
       {LibTmux.Pane, :wait_for_text, 4},
       {LibTmux.Pane, :wait_for_text!, 4},
       {LibTmux, :wait_for_text, 4},
       {LibTmux, :wait_for_text!, 4}
     ]},
    {:link_window, [{LibTmux.Window, :link, 5}, {LibTmux.Window, :link!, 5}]},
    {:unlink_window, [{LibTmux.WindowLink, :unlink, 3}, {LibTmux.WindowLink, :unlink!, 3}]},
    {:kill_server, [{LibTmux.Server, :kill, 2}, {LibTmux.Server, :kill!, 2}]},
    {:kill_session, [{LibTmux.Session, :kill, 3}, {LibTmux.Session, :kill!, 3}]},
    {:kill_window, [{LibTmux.Window, :kill, 3}, {LibTmux.Window, :kill!, 3}]},
    {:kill_pane, [{LibTmux.Pane, :kill, 3}, {LibTmux.Pane, :kill!, 3}]},
    {:swap_window, [{LibTmux.Window, :swap, 4}, {LibTmux.Window, :swap!, 4}]},
    {:rotate_window, [{LibTmux.Window, :rotate, 3}, {LibTmux.Window, :rotate!, 3}]},
    {:respawn_pane, [{LibTmux.Pane, :respawn, 3}, {LibTmux.Pane, :respawn!, 3}]},
    {:clear_history, [{LibTmux.Pane, :clear_history, 3}, {LibTmux.Pane, :clear_history!, 3}]},
    {:wait_for,
     [
       {LibTmux.Server, :wait_for, 3},
       {LibTmux.Server, :wait_for!, 3},
       {LibTmux, :wait_for, 3},
       {LibTmux, :wait_for!, 3}
     ]}
  ]

  def dispatch, do: @dispatch

  def findings(dispatch \\ @dispatch, options \\ []) do
    require_action? = Keyword.get(options, :require_action?, false)
    loaded? = Code.ensure_loaded?(LibTmux.Action)

    cond do
      loaded? and function_exported?(LibTmux.Action, :control_admitted_actions, 0) and
          function_exported?(LibTmux.Action, :one_shot_only_actions, 0) ->
        admitted = MapSet.new(apply(LibTmux.Action, :control_admitted_actions, []))
        one_shot = MapSet.new(apply(LibTmux.Action, :one_shot_only_actions, []))
        dispatch_keys = MapSet.new(Keyword.keys(dispatch))
        known = MapSet.union(admitted, one_shot)

        overlap_errors =
          admitted
          |> MapSet.intersection(one_shot)
          |> Enum.sort()
          |> Enum.map(&"Action #{inspect(&1)} appears in both control_admitted and one_shot_only")

        missing_dispatch_errors =
          known
          |> MapSet.difference(dispatch_keys)
          |> Enum.sort()
          |> Enum.map(&"Action #{inspect(&1)} missing from TransportSpecCheck @dispatch")

        spec_errors =
          Enum.flat_map(dispatch, fn {kind, funs} ->
            expected =
              cond do
                MapSet.member?(admitted, kind) -> :connection
                MapSet.member?(one_shot, kind) -> :server_only
                true -> :unknown
              end

            Enum.flat_map(funs, &check_function(kind, expected, &1))
          end)

        Enum.sort(overlap_errors ++ missing_dispatch_errors ++ spec_errors)

      require_action? ->
        ["LibTmux.Action transport dispatch lists are missing or not loaded"]

      true ->
        []
    end
  end

  defp check_function(kind, :unknown, {mod, fun, arity}),
    do: [
      "#{inspect(mod)}.#{fun}/#{arity}: action #{inspect(kind)} missing from Action dispatch lists"
    ]

  defp check_function(kind, expected, {mod, fun, arity}) do
    with {:ok, specs} <- Code.Typespec.fetch_specs(mod),
         {_id, forms} when is_list(forms) <- List.keyfind(specs, {fun, arity}, 0) do
      arg1_types = Enum.map(forms, &first_arg/1)
      actual = classify_args(arg1_types, mod)

      if actual == expected do
        []
      else
        [
          "#{inspect(mod)}.#{fun}/#{arity}: @spec arg1 is #{actual}, but Action #{inspect(kind)} requires #{expected}"
        ]
      end
    else
      _ -> ["#{inspect(mod)}.#{fun}/#{arity}: missing @spec for transport check"]
    end
  end

  defp first_arg({:type, _, :bounded_fun, [fun, _]}), do: first_arg(fun)
  defp first_arg({:type, _, :fun, [{:type, _, :product, [arg | _]}, _]}), do: arg
  defp first_arg(_), do: :other

  defp classify_args([], _mod), do: :other

  defp classify_args(types, mod) do
    cond do
      Enum.all?(types, &server_only?(&1, mod)) -> :server_only
      Enum.all?(types, &connection?(&1, mod)) -> :connection
      true -> :other
    end
  end

  defp server_only?({:remote_type, _, [{:atom, _, LibTmux.Server}, {:atom, _, :t}, []]}, _mod),
    do: true

  defp server_only?({:user_type, _, :t, []}, LibTmux.Server), do: true
  defp server_only?(_, _), do: false

  defp connection?(
         {:remote_type, _, [{:atom, _, LibTmux.Action}, {:atom, _, :connection}, []]},
         _mod
       ),
       do: true

  defp connection?({:type, _, :union, members}, mod) do
    has_server? = Enum.any?(members, &server_only?(&1, mod))
    has_control? = Enum.any?(members, &control_type?(&1, mod))

    has_server? and has_control? and
      Enum.all?(members, &(server_only?(&1, mod) or control_type?(&1, mod)))
  end

  defp connection?(_, _), do: false

  defp control_type?({:remote_type, _, [{:atom, _, LibTmux.Control}, {:atom, _, :t}, []]}, _mod),
    do: true

  defp control_type?({:user_type, _, :t, []}, LibTmux.Control), do: true
  defp control_type?(_, _), do: false
end

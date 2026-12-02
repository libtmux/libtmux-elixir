for key <- Map.keys(System.get_env()),
    key in ["TMUX", "TMUX_PANE"] or String.starts_with?(key, "LIBTMUX_SOCKET") do
  System.delete_env(key)
end

ExUnit.start()

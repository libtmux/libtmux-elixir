sandbox = LibTmux.Test.SandboxGuard.enter!()

ExUnit.start(exclude: [:integration], assert_receive_timeout: 1000)
ExUnit.after_suite(fn _result -> LibTmux.Test.SandboxGuard.leave!(sandbox) end)

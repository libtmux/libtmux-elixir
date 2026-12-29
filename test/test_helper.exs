sandbox = LibTmux.Test.SandboxGuard.enter!()

# A loaded CI runner can deliver a message later than ExUnit's 100 ms default.
# 500 ms matches the deadline the control tests give the library, and stays
# below its 750 ms cleanup fallback, so a missed event still fails.
ExUnit.start(exclude: [:integration], assert_receive_timeout: 500)
ExUnit.after_suite(fn _result -> LibTmux.Test.SandboxGuard.leave!(sandbox) end)

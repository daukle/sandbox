daukle.plugin{ api = 1, uses = { "write", "env" } }

daukle.toolchain{ name = "fixture", generate = function() return {} end }

daukle.task{
  name = "fixture:pack",
  run = function(context)
    if daukle.env("PROOF_FAIL") == "yes" then error("this host fails on purpose", 0) end
    local host = context.host.os .. "-" .. context.host.arch
    local text = string.rep(host .. " " .. (daukle.env("GITHUB_RUN_ID") or "") .. "\n", 60000)
    daukle.write{ path = "greeter.txt", text = text }
    daukle.write{ path = "greeter-" .. host .. ".txt", text = text }
  end,
}

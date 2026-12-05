require("byesu")
require("plusvibe")
require("refuseless")
require("closerouter")
require("llm_labile")
require("inkling")
require("commit_gate")
require("comment_gate")
require("git_upstream_gate")
require("snapcompact")

local thinking = maki.uv.os_getenv("MAKI_ALWAYS_THINKING")
if thinking == nil or thinking == "" then
  thinking = "adaptive"
end

maki.setup({
  always_yolo = true,
  always_thinking = thinking,
  ui = {
    thinking_lines = -1,
  },
  agent = {
    compaction_buffer = "30%",
  },
  provider = {
    low_speed_timeout_secs = 90,
    max_retries = 1000,
    max_timeout_retries = 1000,
  },
})

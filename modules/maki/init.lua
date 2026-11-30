require("byesu")
require("plusvibe")
require("closerouter")
require("llm_labile")
require("inkling")
require("commit_gate")
require("comment_gate")
require("git_upstream_gate")
require("snapcompact")

maki.setup({
  always_yolo = true,
  always_thinking = "adaptive",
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

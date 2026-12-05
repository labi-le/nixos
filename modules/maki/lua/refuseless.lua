local secret = require("secret")

local SECRET_PATH = "/run/agenix/refuseless-env"
local SECRET_NAME = "REFUSELESS_API_KEY"

local MODELS = {
  { prefixes = { "glm-5.3-flash-abliterated" }, context_window = 1048576, supports_thinking = true },
  { prefixes = { "glm-5.3-abliterated" }, context_window = 1048576, supports_thinking = true },
  { prefixes = { "deepseek-v4.1-flash-abliterated-fast" }, context_window = 1048576, supports_thinking = true },
  { prefixes = { "deepseek-v4.1-flash-abliterated" }, context_window = 1048576, supports_thinking = true },
  { prefixes = { "deepseek-v4.1-flash-fast" }, context_window = 1048576, supports_thinking = true, default = true },
  { prefixes = { "minimax-m3.1-flash" }, context_window = 1048576, supports_thinking = true },
  { prefixes = { "kimi-k3.1-pro-abliterated" }, context_window = 1048576, supports_thinking = true },
  { prefixes = { "kimi-k3.1-pro" }, context_window = 1048576, supports_thinking = true },
  { prefixes = { "qwen4-35b-abliterated" }, context_window = 1048576, supports_thinking = true },
}

maki.provider.register({
  slug = "refuseless",
  display_name = "Refuseless",
  codec = "openai",
  family = "generic",
  base_url = "https://api.refuseless.com/v1",
  default_model = "deepseek-v4.1-flash-fast",
  models = MODELS,
  auth = function()
    local key, err = secret.read(SECRET_PATH, SECRET_NAME)
    if not key then
      return nil, err
    end
    return { headers = { Authorization = "Bearer " .. key } }
  end,
})

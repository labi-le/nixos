maki.provider.register({
  slug = "inkling",
  display_name = "Inkling rdna4 (local)",
  codec = "openai",
  family = "generic",
  base_url = "http://127.0.0.1:8195/v1",
  auth = function()
    return { headers = {} }
  end,
  default_model = "inkling2-mini-ie",
  models = {
    {
      prefixes = { "inkling2-mini-ie" },
      context_window = 262144,
      max_output_tokens = 8192,
      supports_thinking = true,
      supports_vision = true,
      default = true,
    },
  },
})

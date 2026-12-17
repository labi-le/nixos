{ catalog }:

{
  model_list = catalog.modelList;
  general_settings = {
    master_key = "os.environ/LITELLM_MASTER_KEY";
    database_url = "os.environ/DATABASE_URL";
    enable_health_check_routing = true;
    use_x_forwarded_for = true;
    cancel_on_disconnect = true;
    store_model_in_db = true;
    store_prompts_in_spend_logs = true;
  };
  router_settings = {
    timeout = 900;
    cooldown_time = 600;
    routing_strategy = "simple-shuffle";
    enable_weighted_failover = true;
    max_fallbacks = 2;
    model_group_alias = {
      stt = {
        model = "gigaam-v4";
        hidden = true;
      };
      tts = {
        model = "qwen3-tts";
        hidden = true;
      };
    };
  };
  litellm_settings = {
    telemetry = false;
    drop_params = true;
  };
}

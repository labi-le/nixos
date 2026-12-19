{
  config,
  lib,
  user,
  ...
}:

{
  config = lib.mkIf config.mySystem.traits.llmSecrets {
    age.secrets.litellm-env = {
      file = ../secrets/litellm-env.age;
      owner = user.name;
      group = config.users.users.${user.name}.group;
      mode = "0400";
    };

    age.secrets.llm-labile-env = {
      file = ../secrets/llm-labile-env.age;
      owner = user.name;
      group = config.users.users.${user.name}.group;
      mode = "0400";
    };

    age.secrets.byesu-env = {
      file = ../secrets/byesu-env.age;
      owner = user.name;
      group = config.users.users.${user.name}.group;
      mode = "0400";
    };

    age.secrets.plusvibe-env = {
      file = ../secrets/plusvibe-env.age;
      owner = user.name;
      group = config.users.users.${user.name}.group;
      mode = "0400";
    };

    age.secrets.refuseless-env = {
      file = ../secrets/refuseless-env.age;
      owner = user.name;
      group = config.users.users.${user.name}.group;
      mode = "0400";
    };

  };
}

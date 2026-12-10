{ user, ... }:

{
  services.sunshine = {
    enable = true;
    openFirewall = true;
    settings = {
      capture = "wlr";
      vaapi_strict_rc_buffer = true;
      csrf_allowed_origins = "https://192.168.1.3:47990,https://pc.local:47990";
    };
  };

  users.users.${user.name}.extraGroups = [ "uinput" ];
}

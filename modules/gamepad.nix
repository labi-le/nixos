_:
{
  # hardware.xpadneo.enable = true;

  services.udev.extraRules = ''
    KERNEL=="event*", SUBSYSTEM=="input", ENV{ID_VENDOR_ID}=="3434", ENV{ID_INPUT_JOYSTICK}=="*?", ENV{ID_INPUT_JOYSTICK}=""
  '';
}

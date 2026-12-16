# SD card variant: the base config without K3s, for checking that the hardware
# boots NixOS and as a rescue disk. Filesystems come from the sd-image module.
{ ... }:
{
  # A different name, so the SD system never shows up as the real node.
  networking.hostName = "raspberrypi-sd";

  # No passwords are set anywhere, so without this a broken network would
  # leave no way in. Needs a keyboard and screen on the Pi itself.
  services.getty.autologinUser = "xxczaki";
}

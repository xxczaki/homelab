# The NVMe drive, with the partition layout Raspberry Pi OS created.
{ ... }:
{
  fileSystems."/" = {
    device = "/dev/disk/by-partuuid/3e6aa092-02";
    fsType = "ext4";
    options = [ "noatime" ];
  };

  fileSystems."/boot/firmware" = {
    device = "/dev/disk/by-partuuid/3e6aa092-01";
    fsType = "vfat";
    options = [
      "noatime"
      "noauto"
      "x-systemd.automount"
      "x-systemd.idle-timeout=1min"
    ];
  };
}

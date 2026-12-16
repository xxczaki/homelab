{
  lib,
  pkgs,
  nixos-raspberrypi,
  nixpkgs-unstable,
  ...
}:
let
  unstable = nixpkgs-unstable.legacyPackages.${pkgs.stdenv.hostPlatform.system};
in
{
  imports = [
    nixos-raspberrypi.nixosModules.raspberry-pi-5.base
    ./kata.nix
  ];

  system.stateVersion = "26.05";
  time.timeZone = "Europe/Berlin";

  # --- Boot ---
  # "kernel" keeps several NixOS generations on the firmware partition, so a
  # bad generation can be rolled back from the boot menu.
  boot.loader.raspberry-pi.bootloader = "kernel";
  # The Pi kernel ships with the memory cgroup off; kubelet needs it.
  boot.kernelParams = [
    "cgroup_enable=memory"
    "cgroup_memory=1"
  ];
  # Headless node: no audio, camera, or display overlays.
  hardware.raspberry-pi.config.all = {
    options = {
      camera_auto_detect.enable = false;
      display_auto_detect.enable = false;
    };
    base-dt-params = {
      audio.enable = false;
      # PCIe gen 3 for the NVMe drive
      pciex1_gen = {
        enable = true;
        value = 3;
      };
    };
  };

  # --- Network ---
  networking = {
    hostName = lib.mkDefault "raspberrypi";
    # Keep the name eth0: Cilium's L2 announcements and ipv6-mcast-device
    # (apps/cilium) refer to it.
    usePredictableInterfaceNames = false;
    useDHCP = false;
    useNetworkd = true;
    # Not 10.10.10.53: Pi-hole runs on this node, so the node must resolve
    # names before (and without) it.
    nameservers = [
      "1.1.1.1"
      "9.9.9.9"
    ];
    # No host firewall: Cilium owns the datapath and the node is only reachable
    # from the LAN and the tailnet.
    firewall.enable = false;
  };
  # Cilium installs its own routes and policy rules. Without this, networkd
  # removes them whenever it restarts or reconfigures a link.
  systemd.network.config.networkConfig = {
    ManageForeignRoutes = false;
    ManageForeignRoutingPolicyRules = false;
  };
  # No LLMNR responder: nothing on this network resolves names that way.
  services.resolved.settings.Resolve.LLMNR = "false";
  systemd.network.networks."10-eth0" = {
    matchConfig.Name = "eth0";
    address = [
      "10.10.10.10/24"
      # Fixed link-local address. It is one of the K3s node IPs, so it must
      # not change.
      "fe80::c196:2a41:e1c0:79d7/64"
    ];
    gateway = [ "10.10.10.1" ];
    networkConfig = {
      IPv6AcceptRA = true;
      # Don't generate a second link-local address next to the fixed one.
      IPv6LinkLocalAddressGenerationMode = "none";
    };
    # The router advertises Pi-hole as DNS. See nameservers above.
    ipv6AcceptRAConfig.UseDNS = false;
    linkConfig.RequiredForOnline = "routable";
  };

  # --- Swap ---
  # zram only. Idle pages (browsers, Longhorn, Alloy) compress roughly 4:1
  # with zstd, so a full ~3 GB zram device holds them in under 1 GB of RAM.
  # No disk swap: it would sit on the same NVMe as etcd, and pods swapping to
  # it stall etcd fsyncs. When zram is full, the OOM killer picks a pod.
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 37;
    priority = 100;
  };

  boot.kernel.sysctl = {
    # kubelet requirements (protect-kernel-defaults)
    "vm.panic_on_oom" = 0;
    "vm.overcommit_memory" = 1;
    "kernel.panic" = 10;
    "kernel.panic_on_oops" = 1;

    "fs.inotify.max_user_watches" = 524288;
    "fs.inotify.max_user_instances" = 512;
    # Prefer swapping idle pages to zram over dropping file cache, and read
    # zram pages one at a time (readahead only helps disk swap).
    "vm.swappiness" = 100;
    "vm.page-cluster" = 0;
  };

  # --- Tailscale (host tailscaled) ---
  # Keep this at or above the operator chart in apps/tailscale.
  services.tailscale = {
    enable = true;
    package = unstable.tailscale;
  };

  # --- Access ---
  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
    };
  };
  users.users.xxczaki = {
    isNormalUser = true;
    # wheel is the admin group: its members may use sudo.
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keys = [
      # The key registered on github.com/xxczaki
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFkLZzVF/KjCgHwA0VMxlN2KgyU6t00VdooCYFUlAhV+"
    ];
  };
  security.sudo.wheelNeedsPassword = false;

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    # Lets `nixos-rebuild --target-host` copy closures built elsewhere.
    trusted-users = [ "@wheel" ];
  };

  environment.systemPackages = with pkgs; [
    git
    htop
    vim
  ];
}

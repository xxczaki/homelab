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
  # "kernel" keeps several NixOS generations on the firmware partition. To boot
  # an older one, set os_prefix in config.txt on that partition to
  # nixos/<generation>-default/. There is no boot menu.
  boot.loader.raspberry-pi.bootloader = "kernel";
  boot.kernelParams = [
    # The Pi kernel ships with the memory cgroup off; kubelet needs it.
    "cgroup_enable=memory"
    "cgroup_memory=1"
    # Also off by default: how long programs wait for memory, disk, or CPU.
    # Grafana shows it as node_pressure_*.
    "psi=1"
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
    # names before (and without) it. One is IPv6, in case IPv4 is down. Pods get
    # at most three.
    # All are Quad9: CoreDNS picks one at random and passes on its errors, so
    # with two providers, lookups would fail whenever either has problems.
    nameservers = [
      "9.9.9.9"
      "2620:fe::fe"
      "149.112.112.112"
    ];
    # Decides who can reach the node itself. Traffic to, from, and between pods
    # is up to Cilium's network policies, so everything from pods is accepted
    # here and forwarded traffic isn't filtered.
    nftables.enable = true;
    firewall = {
      enable = true;
      trustedInterfaces = [
        "lxc*"
        "cilium_*"
      ];
      # Pods send from lxc* but the route back goes through cilium_host, so this
      # check would drop their traffic.
      checkReversePath = false;
      # Tailscale SSH doesn't need this port, but the regular SSH server does.
      interfaces.tailscale0.allowedTCPPorts = [ 22 ];
      # SSH from the home network, in case Tailscale is down.
      extraInputRules = ''
        iifname "eth0" ip saddr 10.10.10.0/24 tcp dport 22 accept
        iifname "eth0" ip6 saddr { fd2b:55e1:1a4c:10::/64, fe80::/10 } tcp dport 22 accept
      '';
    };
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
      # Fixed address in the LAN's ULA prefix. It is the node's IPv6 address
      # in K3s, so it must not change. The prefix the ISP delegates does.
      "fd2b:55e1:1a4c:10::10/64"
    ];
    gateway = [ "10.10.10.1" ];
    networkConfig.IPv6AcceptRA = true;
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
    # How much memory the kernel always keeps free. The default on this node is
    # 400 MB, which makes about 1.2 GB count as unavailable, so
    # NodeHighMemoryUsage fires under normal load. With 128 MB, only about
    # 0.45 GB counts as unavailable.
    "vm.min_free_kbytes" = 131072;
  };

  # --- Tailscale (host tailscaled) ---
  # Keep this at or above the operator chart in apps/tailscale.
  services.tailscale = {
    enable = true;
    package = unstable.tailscale;
    # Lets other devices connect directly instead of through a relay.
    openFirewall = true;
    # Tailscale's own firewall rules can stop the Cilium agent from starting:
    # https://github.com/tailscale/tailscale/issues/22363
    extraSetFlags = [ "--netfilter-mode=off" ];
  };

  # --- Access ---
  services.openssh = {
    enable = true;
    # networking.firewall above limits who can connect.
    openFirewall = false;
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

{
  pkgs,
  nixpkgs-unstable,
  ...
}:
let
  unstable = nixpkgs-unstable.legacyPackages.${pkgs.stdenv.hostPlatform.system};
  yaml = pkgs.formats.yaml { };

  # --- Pod Security Admission ---
  psa = yaml.generate "psa.yaml" {
    apiVersion = "apiserver.config.k8s.io/v1";
    kind = "AdmissionConfiguration";
    plugins = [
      {
        name = "PodSecurity";
        configuration = {
          apiVersion = "pod-security.admission.config.k8s.io/v1beta1";
          kind = "PodSecurityConfiguration";
          defaults = {
            enforce = "restricted";
            enforce-version = "latest";
            audit = "restricted";
            audit-version = "latest";
            warn = "restricted";
            warn-version = "latest";
          };
          exemptions = {
            usernames = [ ];
            runtimeClasses = [ ];
            namespaces = [
              "kube-system"
              "pi-hole"
              "tailscale"
              "monitoring"
              "longhorn"
              "default"
              "cilium-test-1"
            ];
          };
        };
      }
    ];
  };

  # Single server, so there is no standby to fail over to. With the default
  # 15s lease / 10s renew deadline, one multi-second etcd stall (swap or NVMe
  # contention) makes the controller-manager or cloud-controller-manager miss
  # a renewal, and k3s exits with "leaderelection lost".
  leaderElection = [
    "leader-elect-lease-duration=60s"
    "leader-elect-renew-deadline=40s"
  ];

  config = yaml.generate "k3s-config.yaml" {
    node-ip = "10.10.10.10,fe80::c196:2a41:e1c0:79d7";
    tls-san = "100.67.31.43";
    cluster-cidr = [
      "10.42.0.0/16"
      "2001:cafe:42::/56"
    ];
    service-cidr = [
      "10.43.0.0/16"
      "2001:cafe:43::/112"
    ];
    # Cilium replaces flannel, kube-proxy and the network policy controller.
    flannel-backend = "none";
    disable-network-policy = true;
    disable-kube-proxy = true;
    disable = [
      "traefik"
      "servicelb"
      "local-storage"
    ];
    cluster-init = true;
    protect-kernel-defaults = true;
    secrets-encryption = true;
    kube-apiserver-arg = [
      "enable-admission-plugins=NodeRestriction"
      "admission-control-config-file=${psa}"
      # Public OIDC issuer for service account tokens (discovery docs on GitHub
      # Pages, see oidc/). The trailing "-" makes k3s prepend it, so it signs
      # new tokens while the in-cluster default issuer stays accepted.
      "service-account-issuer-=https://xxczaki.github.io/homelab"
      "service-account-jwks-uri=https://xxczaki.github.io/homelab/openid/v1/jwks.json"
    ];
    kube-controller-manager-arg = [ "terminated-pod-gc-threshold=10" ] ++ leaderElection;
    kube-scheduler-arg = leaderElection;
    kube-cloud-controller-manager-arg = leaderElection;
    kubelet-arg = [
      "streaming-connection-idle-timeout=5m"
      # TLS 1.3 only: Go offers hybrid post-quantum key exchange
      # (X25519MLKEM768) only in TLS 1.3, so this blocks downgrades to classical
      # ECDHE. The cipher suite list below then only matters if this is relaxed.
      "tls-min-version=VersionTLS13"
      "tls-cipher-suites=TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384,TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256,TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305,TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305"
      "image-gc-high-threshold=60"
      "image-gc-low-threshold=40"
    ];
  };

  kataRuntime = pkgs.writeText "kata.toml" ''
    [plugins."io.containerd.cri.v1.runtime".containerd.runtimes.kata-qemu]
      runtime_type = "io.containerd.kata.v2"
      runtime_path = "/opt/kata/runtime-rs/bin/containerd-shim-kata-v2"
      privileged_without_host_devices = true

    [plugins."io.containerd.cri.v1.runtime".containerd.runtimes.kata-qemu.options]
      ConfigPath = "/opt/kata/share/defaults/kata-containers/runtime-rs/configuration-qemu-runtime-rs.toml"
  '';
in
{
  # --- K3s ---
  # The version comes from flake.lock (nixpkgs-unstable). Upgrades are a lock
  # bump plus a rebuild. It must never go below what the node last ran: etcd
  # can't be downgraded.
  services.k3s = {
    enable = true;
    package = unstable.k3s_1_37;
    role = "server";
    configPath = config;
  };

  systemd.services.k3s = {
    # GOGC=50 runs the Go GC at 1.5x live heap instead of 2x, so the k3s
    # server holds ~800 MB instead of ~1.2 GB for a ~550 MB live heap.
    environment.GOGC = "50";
    # Keep the k3s cgroup (server with embedded etcd, containerd, shims) out
    # of swap. With swappiness=100 the kernel swaps part of the k3s heap, and
    # GC plus etcd applies then wait on swap-ins when pods fill zram.
    serviceConfig.MemorySwapMax = 0;
  };

  boot.kernelModules = [
    "br_netfilter"
    "overlay"
    "iscsi_tcp"
  ];

  # Register the Kata runtime (kata.nix) with K3s' containerd.
  systemd.tmpfiles.settings."10-kata-containerd" = {
    "/var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d".d.mode = "0755";
    "/var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d/kata.toml"."L+".argument =
      "${kataRuntime}";
  };

  # --- Longhorn host requirements ---
  services.openiscsi = {
    enable = true;
    # The initiator name Raspberry Pi OS generated.
    name = "iqn.1993-08.org.debian:01:a0434d7879ee";
  };
  boot.supportedFilesystems = [ "nfs" ];
  environment.systemPackages = with pkgs; [
    cryptsetup
    nfs-utils
    openiscsi
  ];
  # Longhorn enters the host's mount namespace and looks for iscsiadm, mount
  # and friends on a fixed PATH that NixOS doesn't populate.
  systemd.tmpfiles.rules = [ "L+ /usr/local/bin - - - - /run/current-system/sw/bin/" ];
}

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
            ];
          };
        };
      }
    ];
  };

  # --- Audit log ---
  # Records who changed what and who accessed Secrets, but never the contents.
  # The first rule that matches a request applies.
  auditPolicy = yaml.generate "audit-policy.yaml" {
    apiVersion = "audit.k8s.io/v1";
    kind = "Policy";
    omitStages = [ "RequestReceived" ];
    rules = [
      {
        level = "Metadata";
        resources = [
          {
            group = "";
            resources = [ "secrets" ];
          }
        ];
      }
      # Background traffic, e.g., heartbeats and status updates
      {
        level = "None";
        resources = [
          {
            group = "";
            resources = [
              "events"
              "endpoints"
            ];
          }
          { group = "events.k8s.io"; }
          { group = "coordination.k8s.io"; }
          { group = "discovery.k8s.io"; }
          { group = "authentication.k8s.io"; }
          { group = "authorization.k8s.io"; }
        ];
      }
      {
        level = "None";
        resources = [
          {
            group = "";
            resources = [ "*/status" ];
          }
          {
            group = "apps";
            resources = [ "*/status" ];
          }
          {
            group = "longhorn.io";
            resources = [ "*/status" ];
          }
        ];
      }
      {
        level = "None";
        nonResourceURLs = [ "*" ];
      }
      # Opening a shell in a pod can count as a "get", so this has to come before
      # the rule that skips reads.
      {
        level = "Metadata";
        resources = [
          {
            group = "";
            resources = [
              "pods/exec"
              "pods/attach"
              "pods/portforward"
              "pods/proxy"
              "services/proxy"
              "nodes/proxy"
            ];
          }
        ];
      }
      {
        level = "None";
        verbs = [
          "get"
          "list"
          "watch"
        ];
      }
      { level = "Metadata"; }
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
    node-ip = "10.10.10.10,fd2b:55e1:1a4c:10::10";
    tls-san = "100.67.31.43";
    cluster-cidr = [
      "10.42.0.0/16"
      "2001:cafe:42::/56"
    ];
    service-cidr = [
      "10.43.0.0/16"
      "2001:cafe:43::/112"
    ];
    # Cilium replaces flannel, kube-proxy, and the network policy controller.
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
    # The default is AES-CBC, which the Kubernetes docs rate as weak.
    secrets-encryption-provider = "secretbox";
    kube-apiserver-arg = [
      # DenyServiceExternalIPs: nothing here uses Service externalIPs, and
      # they let anyone who can create a Service hijack traffic to any IP.
      "enable-admission-plugins=NodeRestriction,DenyServiceExternalIPs"
      # TLS 1.3 only, on the API server and the K3s listener in front of it.
      # Go offers hybrid post-quantum key exchange (X25519MLKEM768) only in
      # TLS 1.3, so this blocks downgrades to classical ECDHE.
      "tls-min-version=VersionTLS13"
      "admission-control-config-file=${psa}"
      # Public OIDC issuer for service account tokens (discovery docs on GitHub
      # Pages, see oidc/). The trailing "-" makes k3s prepend it, so it signs
      # new tokens while the in-cluster default issuer stays accepted.
      "service-account-issuer-=https://xxczaki.github.io/homelab"
      "service-account-jwks-uri=https://xxczaki.github.io/homelab/openid/v1/jwks.json"
      # Pod tokens expire after the hour the kubelet asks for, and the kubelet
      # swaps in a fresh one before that. By default the API server quietly
      # stretches them to a year for clients that never reload the file.
      "service-account-extend-token-expiration=false"
      # Keeps up to 5 files of 100 MB for 30 days.
      "audit-policy-file=${auditPolicy}"
      "audit-log-path=/var/log/k3s-audit/audit.log"
      "audit-log-maxsize=100"
      "audit-log-maxbackup=4"
      "audit-log-maxage=30"
    ];
    kube-controller-manager-arg = [ "terminated-pod-gc-threshold=10" ] ++ leaderElection;
    kube-scheduler-arg = leaderElection;
    kube-cloud-controller-manager-arg = leaderElection;
    kubelet-arg = [
      "streaming-connection-idle-timeout=5m"
      # TLS 1.3 only, same as the API server. No cipher suite list: Go does
      # not let TLS 1.3 suites be configured, and all of them are strong.
      # CIS control 4.2.12 asks for a tls-cipher-suites list and a scanner
      # will flag it as missing. That list only restricts TLS 1.2, which is
      # not allowed here at all, so this is stricter than the control.
      "tls-min-version=VersionTLS13"
      "image-gc-high-threshold=60"
      "image-gc-low-threshold=40"
      # Cap on processes and threads per pod, so a fork bomb or a thread leak
      # in one pod cannot use up the node's PIDs. The busiest pod (the Longhorn
      # instance manager) peaks at about 400.
      "pod-max-pids=4096"
      # Keeps 3 GiB for k3s, the host, and zram, so all pods together get at
      # most about 4.9 GiB. Past that the kernel kills a container instead of
      # starving k3s.
      "kube-reserved=memory=3Gi"
      # Evict a pod before the cap is reached: first the ones using more than
      # they requested, lowest priority first (the Wicek account browser).
      # The kubelet's "available" runs about 0.95 GiB above MemAvailable here,
      # so 1600Mi means roughly 650 MiB are really left. This is a soft
      # threshold because a hard one would also shrink what pods can request.
      "eviction-soft=memory.available<1600Mi"
      "eviction-soft-grace-period=memory.available=30s"
      "eviction-max-pod-grace-period=15"
      # Containers that set no seccomp profile get the runtime's default one
      # instead of running unconfined. Privileged containers and ones that
      # ask for Unconfined (the Cilium agent) are not affected.
      "seccomp-default=true"
    ];
  };

  # --- Shutdown order ---
  # Without this, systemd stops K3s and every container at once. Longhorn can be
  # gone before its volumes are unmounted, and nothing tells Kata's shim to exit,
  # so systemd waits 5 minutes for it.
  # The kubelet stops one group at a time, lowest priority first, and waits for
  # its volumes to be unmounted. These are upper limits, it moves on when done.
  gracefulShutdown = yaml.generate "graceful-shutdown.yaml" {
    apiVersion = "kubelet.config.k8s.io/v1beta1";
    kind = "KubeletConfiguration";
    shutdownGracePeriodByPodPriority = [
      # Everything else
      {
        priority = 0;
        shutdownGracePeriodSeconds = 60;
      }
      # longhorn-critical
      {
        priority = 1000000000;
        shutdownGracePeriodSeconds = 30;
      }
      # system-cluster-critical and system-node-critical: Cilium and CoreDNS
      {
        priority = 2000000000;
        shutdownGracePeriodSeconds = 15;
      }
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
  # bump plus a rebuild.
  # TODO: take K3s from stable nixpkgs once it carries this version.
  services.k3s = {
    enable = true;
    package = unstable.k3s_1_37;
    role = "server";
    configPath = config;
  };

  systemd.services.k3s = {
    # The kubelet only reads this file when it starts.
    restartTriggers = [ gracefulShutdown ];
    # GOGC=50 runs the Go GC at 1.5x live heap instead of 2x, so the k3s
    # server's heap grows to ~1.1 GB instead of ~1.4 GB for ~700 MB of live
    # data. About a third of that is CRD schemas, so every new CRD adds to it.
    environment.GOGC = "50";
    # Keep the k3s cgroup (server with embedded etcd, containerd, shims) out
    # of swap. With swappiness=100 the kernel swaps part of the k3s heap, and
    # GC plus etcd applies then wait on swap-ins when pods fill zram.
    serviceConfig.MemorySwapMax = 0;
    # Never reclaim this much from k3s. Its heap can't be swapped, but without
    # this the kernel drops its binary and etcd pages under pressure, and k3s
    # stalls reading them back. Keep this close to what k3s needs (about
    # 1.7 GiB of heap plus 200 MiB of files): with 2560M it held on to 700 MiB
    # of page cache, and every pod had to reread its files from disk.
    serviceConfig.MemoryMin = "1900M";
  };
  # MemoryMin only works if the parent cgroup has it too.
  systemd.slices.system.sliceConfig.MemoryMin = "1900M";

  # Tetragon alerts on every module loaded while it runs, so what the pods need
  # is loaded here, before it starts. See kata.nix for the Kata modules.
  boot.kernelModules = [
    "br_netfilter"
    "overlay"
    "iscsi_tcp"
    # Encrypted Longhorn volumes
    "dm_crypt"
    # NAT rules
    "nft_masq"
    "nft_nat"
    # The boot partition, which nixos-rebuild mounts
    "nls_cp437"
  ];

  systemd.tmpfiles.settings."10-k3s-audit"."/var/log/k3s-audit".d.mode = "0700";

  # The kubelet has no flag for this, only a config file.
  systemd.tmpfiles.settings."10-k3s-kubelet" = {
    "/var/lib/rancher/k3s/agent/etc/kubelet.conf.d".d.mode = "0700";
    "/var/lib/rancher/k3s/agent/etc/kubelet.conf.d/10-graceful-shutdown.conf"."L+".argument =
      "${gracefulShutdown}";
  };
  # How long the kubelet may hold up a shutdown. Has to cover the sum of the
  # limits in gracefulShutdown.
  services.logind.settings.Login.InhibitDelayMaxSec = 120;

  # Register the Kata runtime (kata.nix) with K3s' containerd.
  systemd.tmpfiles.settings."10-kata-containerd" = {
    "/var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d".d.mode = "0755";
    "/var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d/kata.toml"."L+".argument =
      "${kataRuntime}";
  };

  # --- Longhorn host requirements ---
  services.openiscsi = {
    enable = true;
    name = "iqn.1993-08.org.debian:01:a0434d7879ee";
  };
  environment.systemPackages = with pkgs; [
    cryptsetup
    openiscsi
  ];
  # Longhorn enters the host's mount namespace and looks for iscsiadm, mount,
  # and friends on a fixed PATH that NixOS doesn't populate.
  systemd.tmpfiles.rules = [ "L+ /usr/local/bin - - - - /run/current-system/sw/bin/" ];
}

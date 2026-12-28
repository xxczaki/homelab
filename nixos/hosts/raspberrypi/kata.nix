# Kata Containers (VM-isolated pods, RuntimeClass in apps/kata).
#
# The upstream static release is used as is: its binaries are statically
# linked, and its config files point at /opt/kata, so the tree is linked there.
{ pkgs, ... }:
let
  # Renovate updates this together with the sha256 below.
  version = "4.5.0";

  defaultMemoryMb = 256;

  # Merged over Kata's shipped runtime-rs configuration files
  overrides = pkgs.writeText "50-homelab.toml" ''
    [hypervisor.qemu]
    enable_annotations = []
    default_memory = ${toString defaultMemoryMb}
    # Free page reporting through the balloon device, so memory the guest frees
    # goes back to the host instead of staying resident in QEMU
    reclaim_guest_freed_memory = true

    [agent.kata.mem_agent]
    # Ages and evicts cold guest page cache, which free page reporting then
    # returns to the host
    mem_agent_enable = true
  '';

  kata = pkgs.stdenvNoCC.mkDerivation {
    pname = "kata-static";
    inherit version;

    src = pkgs.fetchurl {
      url = "https://github.com/kata-containers/kata-containers/releases/download/${version}/kata-static-${version}-arm64.tar.zst";
      sha256 = "d973644884a1fcb3bcb754479695b0606c565a71ecfb1c2e8e7470b06df0528f";
    };

    nativeBuildInputs = [ pkgs.zstd ];

    dontUnpack = true;
    dontConfigure = true;
    dontBuild = true;
    # Leave the prebuilt binaries and guest images exactly as shipped.
    dontFixup = true;

    installPhase = ''
      mkdir -p $out
      tar --zstd -xf $src -C $out --strip-components=3 ./opt/kata
      install -Dm644 ${overrides} \
        $out/share/defaults/kata-containers/runtime-rs/config.d/50-homelab.toml
    '';
  };
in
{
  systemd.tmpfiles.rules = [ "L+ /opt/kata - - - - ${kata}" ];

  # What the VMs use for networking and for talking to the host. Loaded at boot
  # for the reason in k3s.nix.
  boot.kernelModules = [
    "act_mirred"
    "cls_u32"
    "vhost_net"
    "vhost_vsock"
  ];
}

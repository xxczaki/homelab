{
  description = "Homelab node – Raspberry Pi 5 running K3s on NixOS";

  inputs = {
    # Pi 5 kernel, firmware and bootloader. Its own nixpkgs (stable) is the
    # system's nixpkgs, so the kernel comes from its binary cache.
    nixos-raspberrypi.url = "github:nvmd/nixos-raspberrypi/main";

    # Only for packages that must not lag: k3s (etcd can't be downgraded) and
    # tailscale (kept in step with the operator chart in apps/tailscale).
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  nixConfig = {
    extra-substituters = [ "https://nixos-raspberrypi.cachix.org" ];
    extra-trusted-public-keys = [
      "nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI="
    ];
  };

  outputs =
    {
      self,
      nixos-raspberrypi,
      ...
    }@inputs:
    let
      mkHost =
        modules:
        nixos-raspberrypi.lib.nixosSystem {
          specialArgs = inputs;
          modules = [ ./hosts/raspberrypi ] ++ modules;
        };
    in
    {
      nixosConfigurations = {
        # The node itself, booting from NVMe.
        raspberrypi = mkHost [
          ./hosts/raspberrypi/nvme.nix
          ./hosts/raspberrypi/k3s.nix
        ];

        # Same base config on an SD card, without K3s. Used to check that the
        # hardware boots NixOS before touching the NVMe, and as a rescue disk.
        raspberrypi-sd = mkHost [
          nixos-raspberrypi.nixosModules.sd-image
          ./hosts/raspberrypi/sd.nix
        ];
      };

      packages.aarch64-linux.sd-image = self.nixosConfigurations.raspberrypi-sd.config.system.build.sdImage;
    };
}

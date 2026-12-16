{
  description = "Homelab node – Raspberry Pi 5 running K3s on NixOS";

  inputs = {
    # Pi 5 kernel, firmware, and bootloader. Its own nixpkgs (stable) is the
    # system's nixpkgs, so the kernel comes from its binary cache.
    nixos-raspberrypi.url = "github:nvmd/nixos-raspberrypi/main";

    # Only for K3s and Tailscale, which stable nixpkgs carries in older
    # versions than the cluster runs.
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  nixConfig = {
    extra-substituters = [ "https://nixos-raspberrypi.cachix.org" ];
    extra-trusted-public-keys = [
      "nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI="
    ];
  };

  outputs =
    { nixos-raspberrypi, ... }@inputs:
    {
      nixosConfigurations.raspberrypi = nixos-raspberrypi.lib.nixosSystem {
        specialArgs = inputs;
        modules = [
          ./hosts/raspberrypi
          ./hosts/raspberrypi/nvme.nix
          ./hosts/raspberrypi/k3s.nix
        ];
      };
    };
}

{
  description = "Open CAS (lhns fork) for NixOS: kernel module, userspace and a NixOS module";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  # The fork adds a per-IO-class cache mode, flush skipping and bio coalescing; OCF is a submodule.
  inputs.open-cas-src = {
    # TEMPORARY: the feature branch commit with shared_read_miss_lock on by default; becomes
    # ?ref=refs/tags/v26.03.3%2Bmode.8&submodules=1 once that tag exists.
    url = "git+https://github.com/lhns/open-cas-linux?ref=refs/heads/feat/shared-read-miss-lock&rev=703079b11676887a79869d027104433705f2576e&submodules=1";
    flake = false;
  };

  outputs =
    {
      self,
      nixpkgs,
      open-cas-src,
    }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      ocPkgs = import nixpkgs {
        inherit system;
        overlays = [ self.overlays.default ];
      };
      ocKernels = ocPkgs.linuxKernel.packages;
    in
    {
      overlays.default = import ./nix/overlays/open-cas.nix { inherit open-cas-src; };

      formatter.${system} = pkgs.nixfmt;

      packages.${system} = {
        open-cas = ocPkgs.open-cas;
        open-cas-kmod = ocPkgs.linuxPackages.open-cas;
        default = ocPkgs.open-cas;
      };

      nixosModules = rec {
        opencas =
          { ... }:
          {
            imports = [ ./nix/modules/opencas.nix ];
            nixpkgs.overlays = [ self.overlays.default ];
          };
        default = opencas;
      };

      checks.${system} = {
        opencas = import ./nix/tests/opencas.nix { inherit pkgs self; };
        override = import ./nix/tests/override.nix { inherit pkgs self; };
        missing-cache = import ./nix/tests/missing-cache.nix { inherit pkgs self; };
        opencas-config-unit =
          pkgs.runCommand "opencas-config-unit"
            {
              nativeBuildInputs = [ pkgs.python3 ];
            }
            ''
              cd ${self}
              python3 -B -m unittest discover -v -s nix/tests/opencas-config
              touch $out
            '';
        # Supported kernels (5.10 to 7.0): the default one is also covered by the VM test.
        open-cas-kmod-lts = ocKernels.linux_6_12.open-cas;
        open-cas-kmod-latest = ocKernels.linux_6_18.open-cas;
        open-cas-kmod-5_10 = ocKernels.linux_5_10.open-cas;
        open-cas-kmod-5_15 = ocKernels.linux_5_15.open-cas;
        open-cas-kmod-6_1 = ocKernels.linux_6_1.open-cas;
        open-cas-kmod-6_6 = ocKernels.linux_6_6.open-cas;
        formatting =
          pkgs.runCommand "formatting"
            {
              nativeBuildInputs = [
                pkgs.nixfmt
                pkgs.findutils
              ];
            }
            ''
              cd ${self}
              find . -name '*.nix' -exec nixfmt --check {} +
              touch $out
            '';
      };
    };
}

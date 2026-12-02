{
  description = "Open CAS (lhns fork) for NixOS: kernel module, userspace and a NixOS module";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  # linux_latest here is 7.2+ ; the stable channel may lag behind it.
  inputs.nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";

  # The fork adds a per-IO-class cache mode, flush skipping and bio coalescing; OCF is a submodule.
  inputs.open-cas-src = {
    url = "git+https://github.com/lhns/open-cas-linux?ref=ci/both&submodules=1";
    flake = false;
  };

  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-unstable,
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
      ocUnstable = import nixpkgs-unstable {
        inherit system;
        overlays = [ self.overlays.default ];
      };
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
        # Supported kernels (5.10 to 7.0): the default one is also covered by the VM test.
        open-cas-kmod-lts = ocKernels.linux_6_12.open-cas;
        open-cas-kmod-latest = ocKernels.linux_6_18.open-cas;
        open-cas-kmod-latest-stable = ocPkgs.linuxPackages_latest.open-cas;
        open-cas-kmod-latest-unstable = ocUnstable.linuxPackages_latest.open-cas;
        cmode-eval-test =
          pkgs.runCommandCC "cmode-eval-test" { }
            ''
              d=${open-cas-src}
              cc -Wall -Werror -I$d/casadm -o t $d/test/utils_tests/casadm-cmode/cmode_eval_test.c $d/casadm/cas_cmode_eval.c
              ./t | tee $out
            '';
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

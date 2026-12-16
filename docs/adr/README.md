# Architecture decision records

- [0001](0001-opencas-from-the-fork.md) OpenCAS from the fork as a flake input
- [0002](0002-nix-owns-config-switch-never-touches-caches.md) Nix owns the Open CAS config; a switch never touches running caches
- [0003](0003-runtime-override-of-the-config.md) A host-local override of the Open CAS config, merged at runtime
- [0004](0004-boot-does-not-wait-for-the-caches.md) Boot does not wait for the caches; consumers gate themselves
- [0005](0005-consumers-check-their-own-cores.md) Consumers check their own cores; runtime only loads caches
- [0006](0006-nonblocking-cleaner.md) A cleaner that does not block foreground I/O (proposed)

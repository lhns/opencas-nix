# Shared by userspace.nix and kmod.nix; `src` is the open-cas-src flake input.
{ src }:
rec {
  version = "26.03.3+mode.11";

  # The fork's tools/cas_version_gen.sh numbers a build by the commit count of the checkout
  # (`git rev-list --count`), which is the flake input's revCount (the Nix source has no .git).
  build = src.revCount;
  casVersion = "26.03.3.${toString build}.release";

  # Format: "%02d.%02d.%01d.%04d.%s" of main, major, minor, commit count, release type (a tag: release).
  prepareVersion = ''
    mkdir -p .metadata
    cat > .metadata/cas_version <<'EOV'
    CAS_VERSION_MAIN=26
    CAS_VERSION_MAJOR=3
    CAS_VERSION_MINOR=3
    CAS_VERSION_BUILD=${toString build}
    CAS_VERSION_RELEASE=release
    CAS_VERSION=${casVersion}
    EOV
  '';
}

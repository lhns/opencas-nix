# Shared by userspace.nix and kmod.nix.
rec {
  version = "26.03.3+mode.10";

  # tools/cas_version_gen.sh numbers a build by the merge commits of the tag
  # (`git log --merges --oneline | wc -l`); the Nix source has no .git, so the number is recorded
  # here and CI (`cas-version` job) recomputes it from the locked rev. DKMS on the CentOS hosts
  # reports the same string, so tools that identify the fork tag by version see the same value.
  build = 1062;
  casVersion = "26.03.3.${toString build}.release";

  # Format: "%02d.%02d.%01d.%04d.%s" of main, major, minor, merge count, release type (a tag: release).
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

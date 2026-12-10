# nightly.yml: if dpkg -s clang libclang-dev pkg-config >/dev/null 2>&1; then echo "clang libclang-dev pkg-config: 

Skip apt when the runner image already has these (tests/test_ci_apt_skips_baked_packages.py).

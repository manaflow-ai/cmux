#!/bin/sh
# The cmux deb/rpm postinst. It only launches; the drain is Rust (`cmux host package-upgraded`,
# cmux-tui/crates/cmux-host/src/package_upgrade.rs): after an upgrade it waits until no acpmux
# turn or permission wait runs, then restarts what runs the replaced binaries so the new daemons
# adopt the agents; past its bound it restarts nothing, marks "update pending" (with this
# package's version, which linux-archive.py writes over @VERSION@) and arms one retry timer.
# A fresh install starts nothing (the unit stays disabled). The drain runs in a transient unit
# so dpkg/rpm never wait on it; one already draining (a second upgrade) keeps going and applies
# the newest binaries. Never fails the install.
upgrade=
case "$1" in
  configure) [ -n "$2" ] && upgrade=1 ;;   # deb: configure <old version> on upgrade
  2) upgrade=1 ;;                          # rpm %post: 2 = upgrade
esac
[ -n "$upgrade" ] || {
  command -v systemctl >/dev/null 2>&1 || exit 0
  [ -d "${CMUX_PKG_SYSTEMD_DIR:-/run/systemd/system}" ] || exit 0
  systemctl enable cmux-repo-sync.timer >/dev/null 2>&1 || true
  exit 0
}
command -v systemd-run >/dev/null 2>&1 || exit 0
[ -d "${CMUX_PKG_SYSTEMD_DIR:-/run/systemd/system}" ] || exit 0
systemctl enable cmux-repo-sync.timer >/dev/null 2>&1 || true
systemd-run --no-block --quiet --collect --unit=cmux-package-upgraded \
  --description="cmux: drain sessions, then restart on the upgraded package" \
  /usr/bin/cmux host package-upgraded --version '@VERSION@' >/dev/null 2>&1 || true
exit 0

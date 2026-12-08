#!/usr/bin/env bash
# Removes the settings install.sh added to sshd, and puts back the original
# Diffie-Hellman moduli. Leaves ufw and fail2ban as they are (see README.md).
# https://github.com/andregabrielmelo/ssh-hardening
set -euo pipefail

readonly DROPIN_DIR=/etc/ssh/sshd_config.d
readonly MODULI=/etc/ssh/moduli
readonly BACKUP_ROOT=/var/backups/ssh-hardening

die() {
    echo "uninstall.sh: $*" >&2
    exit 1
}

info() { echo "==> $*"; }

reload=true
case "${1:-}" in
"") ;;
--no-reload) reload=false ;;
-h | --help)
    echo "Usage: sudo ./uninstall.sh [--no-reload]"
    exit 0
    ;;
*) die "unknown option '$1' (see --help)" ;;
esac

((EUID == 0)) || die "run it as root (sudo ./uninstall.sh)"

rm -f "$DROPIN_DIR"/{05-local,10-hardening,11-rsa-size}.conf
info "Removed the settings from $DROPIN_DIR"

# install.sh keeps the moduli from before its first run.
if [[ -f "$BACKUP_ROOT/moduli.orig" ]]; then
    cp -a "$BACKUP_ROOT/moduli.orig" "$MODULI"
    info "Put back the original $MODULI"
fi

[[ -d /run/sshd ]] || install -d -m 755 /run/sshd
sshd -t || die "sshd rejects the remaining settings (see above); nothing was reloaded"

if ! $reload; then
    info "Not reloading sshd (--no-reload)"
elif command -v systemctl >/dev/null && systemctl is-active --quiet ssh.service; then
    systemctl reload ssh.service
    info "Reloaded sshd"
fi

echo "Done. sshd now uses $DROPIN_DIR's other files and /etc/ssh/sshd_config again."

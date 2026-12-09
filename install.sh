#!/usr/bin/env bash
# Installs the hardened sshd settings, and optionally fail2ban and ufw.
# https://github.com/andregabrielmelo/ssh-hardening
set -euo pipefail
umask 022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly SSHD_CONFIG=/etc/ssh/sshd_config
readonly DROPIN_DIR=/etc/ssh/sshd_config.d
readonly MODULI=/etc/ssh/moduli
readonly BACKUP_ROOT=/var/backups/ssh-hardening
readonly MIN_RSA_BITS=3072
# Any address will do: sshd -T only needs one to evaluate Match blocks.
readonly TEST_ADDR=203.0.113.1

usage() {
    cat <<'EOF'
Usage: sudo ./install.sh --user NAME [options]

Hardens the OpenSSH server: keys only, no root, only the listed users, no
forwarding, modern cryptography. Run it from a session you keep open, and log
in again from a new terminal before closing it.

  --user NAME            Allow NAME to log in over SSH (repeatable, required).
                         NAME must already log in with a key.
  --permit-open HOST:PORT
                         Allow local port forwarding (ssh -L) to HOST:PORT and
                         nowhere else (repeatable); HOST:* allows any port on
                         HOST. Without it, no forwarding.
  --fail2ban             Install fail2ban with the sshd jail in fail2ban/.
  --ufw                  Turn on ufw: deny incoming, allow SSH and --allow.
  --allow PORT/PROTO     With --ufw, also allow PORT/PROTO, such as 443/tcp
                         (repeatable).
  --no-reload            Don't reload sshd (for tests); the settings apply at
                         its next start.
  -h, --help             Show this help.

Example (the Cartly server):
  sudo ./install.sh --user deploy --permit-open '127.0.0.1:*' \
      --fail2ban --ufw --allow 80/tcp --allow 443/tcp
EOF
}

die() {
    echo "install.sh: $*" >&2
    exit 1
}

info() { echo "==> $*"; }

apt_install() {
    apt-get update -q
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$@"
}

users=()
permit_open=()
allow=()
fail2ban=false
ufw=false
reload=true

while (($# > 0)); do
    case "$1" in
    --user | --permit-open | --allow)
        (($# >= 2)) || die "$1 needs a value"
        case "$1" in
        --user) users+=("$2") ;;
        --permit-open) permit_open+=("$2") ;;
        --allow) allow+=("$2") ;;
        esac
        shift 2
        ;;
    --fail2ban) fail2ban=true && shift ;;
    --ufw) ufw=true && shift ;;
    --no-reload) reload=false && shift ;;
    -h | --help) usage && exit 0 ;;
    *) die "unknown option '$1' (see --help)" ;;
    esac
done

# --- Checks before changing anything -----------------------------------------

((EUID == 0)) || die "run it as root (sudo ./install.sh ...)"
((${#users[@]} > 0)) || die "name at least one --user who may log in (see --help)"
command -v sshd >/dev/null || die "sshd not found: install openssh-server first"
grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSHD_CONFIG" ||
    die "$SSHD_CONFIG doesn't include $DROPIN_DIR/*.conf; add 'Include $DROPIN_DIR/*.conf' at its top"

for user in "${users[@]}"; do
    [[ "$user" =~ ^[a-z_][a-z0-9_.-]*$ ]] || die "'$user' isn't a valid user name"
done
for target in "${permit_open[@]}"; do
    [[ "$target" =~ ^[^[:space:]:]+:([0-9]+|\*)$ ]] || die "--permit-open '$target' isn't HOST:PORT or HOST:*"
done
for rule in "${allow[@]}"; do
    [[ "$rule" =~ ^[0-9]+(:[0-9]+)?/(tcp|udp)$ ]] || die "--allow '$rule' isn't PORT/tcp or PORT/udp"
done
((${#allow[@]} == 0)) || $ufw || die "--allow needs --ufw"

# Whoever runs this through sudo must still be able to log in afterwards.
if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != root ]]; then
    grep -qx "$SUDO_USER" <<<"$(printf '%s\n' "${users[@]}")" ||
        die "you ($SUDO_USER) aren't in --user, so you couldn't log in again; add --user $SUDO_USER"
fi

# sshd -t needs its privilege separation directory, which systemd only makes
# when it starts sshd (with socket activation, at the first connection).
[[ -d /run/sshd ]] || install -d -m 755 /run/sshd

# Does this OpenSSH know RequiredRSASize (9.1 and later)?
probe="$(mktemp)"
printf 'RequiredRSASize %s\n' "$MIN_RSA_BITS" >"$probe"
if sshd -t -f "$probe" 2>/dev/null; then rsa_size_supported=true; else rsa_size_supported=false; fi
rm -f "$probe"

# Every allowed user needs a key sshd will still accept, or they're locked out.
for user in "${users[@]}"; do
    home="$(getent passwd "$user" | cut -d: -f6)" || die "user '$user' doesn't exist"
    keys="$home/.ssh/authorized_keys"
    [[ -s "$keys" ]] || die "$keys is missing or empty: copy a key first (ssh-copy-id $user@<server>)"
    fingerprints="$(ssh-keygen -lf "$keys" 2>/dev/null)" || die "$keys has no key ssh-keygen can read"
    if $rsa_size_supported; then
        usable="$(awk -v min="$MIN_RSA_BITS" '$NF != "(RSA)" || $1 >= min' <<<"$fingerprints")"
        [[ -n "$usable" ]] ||
            die "$user only has RSA keys shorter than $MIN_RSA_BITS bits; add an Ed25519 key (ssh-keygen -t ed25519)"
        if [[ "$usable" != "$fingerprints" ]]; then
            echo "warning: $user's RSA keys shorter than $MIN_RSA_BITS bits will stop working" >&2
        fi
    fi
done

# --- Back up, so any failure below puts everything back -----------------------

install -d -m 700 "$BACKUP_ROOT"
backup="$(mktemp -d "$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)-XXXX")"
cp -a "$SSHD_CONFIG" "$DROPIN_DIR" "$MODULI" "$backup/"
# The moduli as the system shipped them, kept once for uninstall.sh.
[[ -f "$BACKUP_ROOT/moduli.orig" ]] || cp -a "$MODULI" "$BACKUP_ROOT/moduli.orig"
info "Backed up the current settings to $backup"

own_files=(05-local.conf 10-hardening.conf 11-rsa-size.conf)
committed=false
restore() {
    $committed && return
    echo "install.sh: putting the previous settings back from $backup" >&2
    for file in "${own_files[@]}"; do rm -f "$DROPIN_DIR/$file"; done
    cp -a "$backup/sshd_config.d/." "$DROPIN_DIR/"
    cp -a "$backup/moduli" "$MODULI"
}
trap restore EXIT

# --- Install the sshd settings ----------------------------------------------

{
    echo "# This server's own settings, written by ssh-hardening's install.sh."
    echo "# Run install.sh again to change them; edits here are overwritten."
    echo "# Sorts before 10-hardening.conf, so these values win over it."
    echo "AllowUsers ${users[*]}"
    if ((${#permit_open[@]} > 0)); then
        echo "AllowTcpForwarding local"
        echo "PermitOpen ${permit_open[*]}"
    fi
} >"$DROPIN_DIR/05-local.conf"
install -m 644 "$SCRIPT_DIR/sshd_config.d/10-hardening.conf" "$DROPIN_DIR/10-hardening.conf"
if $rsa_size_supported; then
    printf '# Refuse RSA keys (user and host) shorter than %s bits.\nRequiredRSASize %s\n' \
        "$MIN_RSA_BITS" "$MIN_RSA_BITS" >"$DROPIN_DIR/11-rsa-size.conf"
else
    rm -f "$DROPIN_DIR/11-rsa-size.conf"
fi
info "Installed the settings in $DROPIN_DIR"

# Diffie-Hellman group exchange: keep only groups of 3072 bits or more.
strong_moduli="$(mktemp)"
awk '/^#/ || $5 >= 3071' "$MODULI" >"$strong_moduli"
if grep -qv '^#' "$strong_moduli"; then
    install -m 644 "$strong_moduli" "$MODULI"
    info "Removed Diffie-Hellman moduli shorter than 3072 bits from $MODULI"
fi
rm -f "$strong_moduli"

if [[ ! -f /etc/ssh/ssh_host_ed25519_key ]]; then
    ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key
    info "Generated the missing Ed25519 host key"
fi

sshd -t || die "sshd rejects the new settings (see above)"

# --- Check the settings sshd will actually use ---------------------------------
# Another file can still win: one in $DROPIN_DIR that sorts before ours, or a
# Match block in $SSHD_CONFIG. Ask sshd itself, as the first allowed user.

effective="$(sshd -T -C "user=${users[0]},host=localhost,addr=$TEST_ADDR")"
problems=()
expect() {
    local key="$1" want="$2" got
    got="$(awk -v k="$key" '$1 == k { $1 = ""; sub(/^ /, ""); print; exit }' <<<"$effective")"
    [[ "$got" == "$want" ]] && return
    local setters
    setters="$(grep -liE "^[[:space:]]*${key}[[:space:]]" "$SSHD_CONFIG" "$DROPIN_DIR"/*.conf | tr '\n' ' ' || true)"
    problems+=("$key is '$got', expected '$want' (set in: ${setters:-nowhere})")
}
expect permitrootlogin no
expect pubkeyauthentication yes
expect authenticationmethods publickey
expect passwordauthentication no
expect kbdinteractiveauthentication no
expect x11forwarding no
expect allowagentforwarding no
if ((${#permit_open[@]} > 0)); then
    expect allowtcpforwarding local
    expect permitopen "${permit_open[*]}"
else
    expect allowtcpforwarding no
fi
for user in "${users[@]}"; do
    grep -qx "allowusers $user" <<<"$effective" || problems+=("allowusers doesn't list $user")
done
if ((${#problems[@]} > 0)); then
    printf '  %s\n' "${problems[@]}" >&2
    die "sshd would not apply the hardened settings; fix or remove the files named above (a 'Match' block in $SSHD_CONFIG applies after everything else) and run install.sh again"
fi

committed=true
info "sshd accepts the settings and applies them"

if ! $reload; then
    info "Not reloading sshd (--no-reload)"
elif command -v systemctl >/dev/null && systemctl is-active --quiet ssh.service; then
    systemctl reload ssh.service
    info "Reloaded sshd: new connections use the new settings, open ones stay"
else
    info "sshd isn't running as ssh.service; it uses the new settings when it next starts"
fi

# --- Firewall ------------------------------------------------------------------

if $ufw; then
    command -v ufw >/dev/null || apt_install ufw
    ufw default deny incoming >/dev/null
    ufw default allow outgoing >/dev/null
    # The ports sshd listens on, from its own settings, so a moved port stays open.
    while read -r port; do
        ufw allow "$port/tcp" comment 'SSH' >/dev/null
    done < <(awk '$1 == "port" { print $2 }' <<<"$effective")
    for rule in "${allow[@]}"; do
        ufw allow "$rule" >/dev/null
    done
    ufw --force enable >/dev/null
    info "ufw is on:"
    ufw status verbose
fi

# --- fail2ban --------------------------------------------------------------------

if $fail2ban; then
    command -v fail2ban-client >/dev/null || apt_install fail2ban
    install -m 644 "$SCRIPT_DIR/fail2ban/jail.d/sshd.local" /etc/fail2ban/jail.d/sshd.local
    fail2ban-client --test >/dev/null || die "fail2ban rejects /etc/fail2ban/jail.d/sshd.local"
    systemctl enable --quiet fail2ban
    systemctl restart fail2ban
    info "fail2ban is on with the sshd jail (sudo fail2ban-client status sshd)"
fi

cat <<EOF

Done. Before you close this session, open a NEW terminal and check that you
can still log in:

    ssh ${users[0]}@<server>

If you can't, undo it from this session with: sudo $SCRIPT_DIR/uninstall.sh
EOF

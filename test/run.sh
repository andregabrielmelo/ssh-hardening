#!/usr/bin/env bash
# Runs install.sh and uninstall.sh inside an Ubuntu container (as root), the
# way CI does. Locally: docker run --rm -v "$PWD:/repo:ro" ubuntu:24.04 /repo/test/run.sh
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

effective() { sshd -T -C user=deploy,host=localhost,addr=203.0.113.1; }

echo "--- Set up openssh-server and a deploy user with a key"
apt-get update -q >/dev/null
DEBIAN_FRONTEND=noninteractive apt-get install -y -q openssh-server >/dev/null
sshd_version="$(dpkg-query -W -f '${Version}' openssh-server)"
echo "openssh-server $sshd_version"
useradd --create-home --shell /bin/bash deploy
install -d -m 700 -o deploy -g deploy /home/deploy/.ssh
ssh-keygen -q -t ed25519 -N '' -f /tmp/deploy_key
install -m 600 -o deploy -g deploy /tmp/deploy_key.pub /home/deploy/.ssh/authorized_keys
cp /etc/ssh/moduli /tmp/moduli.orig

echo "--- install.sh refuses a user without a key"
useradd --create-home nokey
if "$repo/install.sh" --user nokey --no-reload 2>/dev/null; then fail "accepted a user without a key"; fi
[[ ! -e /etc/ssh/sshd_config.d/10-hardening.conf ]] || fail "changed files after refusing"

echo "--- install.sh refuses a short RSA key where RequiredRSASize applies"
useradd --create-home oldkey
install -d -m 700 -o oldkey -g oldkey /home/oldkey/.ssh
ssh-keygen -q -t rsa -b 2048 -N '' -f /tmp/oldkey_key
install -m 600 -o oldkey -g oldkey /tmp/oldkey_key.pub /home/oldkey/.ssh/authorized_keys
if "$repo/install.sh" --user oldkey --no-reload 2>/dev/null; then
    grep -q RequiredRSASize /etc/ssh/sshd_config.d/11-rsa-size.conf 2>/dev/null &&
        fail "accepted a 2048-bit RSA key with RequiredRSASize on"
    echo "(this OpenSSH has no RequiredRSASize, so the key is accepted)"
    "$repo/uninstall.sh" --no-reload >/dev/null
fi

echo "--- A drop-in that sorts first and turns passwords on makes install.sh fail and roll back"
echo 'PasswordAuthentication yes' >/etc/ssh/sshd_config.d/00-bad.conf
if "$repo/install.sh" --user deploy --no-reload 2>/tmp/err; then fail "missed 00-bad.conf"; fi
grep -q '00-bad.conf' /tmp/err || fail "didn't name 00-bad.conf: $(cat /tmp/err)"
[[ ! -e /etc/ssh/sshd_config.d/10-hardening.conf ]] || fail "didn't roll back"
cmp -s /etc/ssh/moduli /tmp/moduli.orig || fail "didn't restore the moduli"
rm /etc/ssh/sshd_config.d/00-bad.conf

echo "--- install.sh with forwarding to one port"
"$repo/install.sh" --user deploy --permit-open 127.0.0.1:18080 --no-reload
sshd -t
config="$(effective)"
for want in "permitrootlogin no" "passwordauthentication no" "kbdinteractiveauthentication no" \
    "authenticationmethods publickey" "allowusers deploy" "allowtcpforwarding local" \
    "permitopen 127.0.0.1:18080" "x11forwarding no" "allowagentforwarding no" "logLevel VERBOSE"; do
    grep -qix "$want" <<<"$config" || fail "expected '$want'"
done
kex="$(grep '^kexalgorithms ' <<<"$config")"
macs="$(grep '^macs ' <<<"$config")"
echo "$kex"
echo "$macs"
grep -q 'ecdh-sha2' <<<"$kex" && fail "NIST curves still in key exchange"
grep -q 'group14' <<<"$kex" && fail "group14 still in key exchange"
grep -qi 'sha1' <<<"$macs" && fail "SHA-1 MAC still allowed"
grep -qv -- '-etm@openssh.com$' <<<"$(tr ',' '\n' <<<"${macs#macs }")" && fail "a MAC without encrypt-then-MAC"
grep -q 'curve25519-sha256' <<<"$kex" || fail "curve25519 missing"
awk '!/^#/ && $5 < 3071 { bad = 1 } END { exit !bad }' /etc/ssh/moduli && fail "short moduli left"
grep -q '^hostkey /etc/ssh/ssh_host_ecdsa_key' <<<"$config" && fail "ECDSA host key still used"

echo "--- A real sshd: key login works, everything else is refused"
/usr/sbin/sshd -E /tmp/sshd.log
client=(ssh -i /tmp/deploy_key -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
"${client[@]}" deploy@127.0.0.1 true || fail "deploy can't log in with its key"
"${client[@]}" -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive \
    deploy@127.0.0.1 true 2>/dev/null && fail "logged in without a key"
"${client[@]}" root@127.0.0.1 true 2>/dev/null && fail "root logged in"
"${client[@]}" -o KexAlgorithms=ecdh-sha2-nistp256 deploy@127.0.0.1 true 2>/dev/null && fail "accepted NIST ECDH"
# Ask for both ports and read sshd's log: it denies one and tries the other.
"${client[@]}" -W 127.0.0.1:18080 deploy@127.0.0.1 </dev/null 2>/dev/null || true
"${client[@]}" -W 127.0.0.1:5432 deploy@127.0.0.1 </dev/null 2>/dev/null || true
sleep 1
grep -q 'to connect to host 127.0.0.1 port 18080, but the request was denied' /tmp/sshd.log &&
    fail "forwarding to the permitted port refused"
grep -q 'to connect to host 127.0.0.1 port 5432, but the request was denied' /tmp/sshd.log ||
    fail "forwarding to another port allowed: $(cat /tmp/sshd.log)"
pkill -x sshd || true

echo "--- install.sh with forwarding to any port on one host"
"$repo/install.sh" --user deploy --permit-open '127.0.0.1:*' --no-reload >/dev/null
grep -qx 'permitopen 127.0.0.1:\*' <<<"$(effective)" || fail "expected 'permitopen 127.0.0.1:*'"
if "$repo/install.sh" --user deploy --permit-open '127.0.0.1' --no-reload 2>/dev/null; then fail "accepted a target without a port"; fi

echo "--- install.sh again without forwarding: no forwarding at all"
"$repo/install.sh" --user deploy --no-reload >/dev/null
grep -qx "allowtcpforwarding no" <<<"$(effective)" || fail "forwarding still on"

echo "--- uninstall.sh"
"$repo/uninstall.sh" --no-reload
sshd -t
[[ ! -e /etc/ssh/sshd_config.d/10-hardening.conf ]] || fail "10-hardening.conf left"
cmp -s /etc/ssh/moduli /tmp/moduli.orig || fail "moduli not restored"

echo "PASS (openssh-server $sshd_version)"

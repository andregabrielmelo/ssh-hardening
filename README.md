# ssh-hardening

A hardened OpenSSH server configuration for Ubuntu, installed with one script, so a new server gets the same SSH setup every time instead of a hand-edited `sshd_config`.

It allows **key logins only**, for **the users you name**, never root, with **no forwarding** (unless you allow one destination), and **modern cryptography** only. It can also set up **fail2ban** and the **ufw** firewall. CI tests it on Ubuntu 22.04, 24.04 and 26.04, including real logins against the hardened sshd.

## Quick start

On the server, as a user that already logs in with an SSH key and can use `sudo`:

```bash
git clone https://github.com/andregabrielmelo/ssh-hardening.git
cd ssh-hardening
sudo ./install.sh --user deploy
```

Then, **before closing that session**, open a new terminal and check you can still log in (`ssh deploy@<server>`). If you can't, undo it from the open session with `sudo ./uninstall.sh`.

Everything, as for a web server that serves HTTP and HTTPS and whose `deploy` user opens a tunnel to a dashboard on `127.0.0.1:18080`:

```bash
sudo ./install.sh --user deploy --permit-open 127.0.0.1:18080 \
    --fail2ban --ufw --allow 80/tcp --allow 443/tcp
```

## Before you run it

1. **A key login works.** From your machine, `ssh-copy-id <user>@<server>`, then `ssh <user>@<server>` must log in without a password. `install.sh` refuses to run for a user with no `~/.ssh/authorized_keys`, and, on OpenSSH 9.1 or later, for one whose only keys are RSA keys shorter than 3072 bits. An Ed25519 key (`ssh-keygen -t ed25519`) is the best choice.
2. **Keep a session open** until you've logged in again from a new terminal. If you run it through `sudo`, your own user must be one of the `--user`s, or the script stops.
3. **Your hosting provider's firewall**, if it has one, allows TCP 22 (only from your own address, if you can), plus whatever the server serves. It's the outer layer in front of ufw.

## Options

| Option | What it does |
| --- | --- |
| `--user NAME` | Allows `NAME` to log in (`AllowUsers`). Repeat it for more users. Required. |
| `--permit-open HOST:PORT` | Allows local port forwarding (`ssh -L`) to `HOST:PORT` and nowhere else (`AllowTcpForwarding local`, `PermitOpen`). `HOST:*` allows any port on `HOST`, for a service whose port changes, such as one Docker publishes on a random port. Repeatable. Without it there's no forwarding at all. |
| `--fail2ban` | Installs fail2ban with [the sshd jail](fail2ban/jail.d/sshd.local): an hour's ban after 5 failures in 10 minutes, longer for repeat offenders. |
| `--ufw` | Turns ufw on: incoming denied, outgoing allowed, and the port(s) sshd listens on allowed. |
| `--allow PORT/PROTO` | With `--ufw`, also allows a port, such as `443/tcp`. Repeatable. |
| `--no-reload` | Installs without reloading sshd (used by the tests). |

Run it again whenever you want to change these: it rewrites the per-server file and checks everything again.

## What it does

1. Checks, before changing anything: it runs as root, `sshd_config` includes `sshd_config.d/*.conf`, every user exists and has a usable key.
2. Backs up `sshd_config`, `sshd_config.d/` and `moduli` to `/var/backups/ssh-hardening/<time>-XXXX/` (and the original `moduli`, once, to `/var/backups/ssh-hardening/moduli.orig`).
3. Installs three files in `/etc/ssh/sshd_config.d/`:
   - [`10-hardening.conf`](sshd_config.d/10-hardening.conf): the settings below, the same on every server.
   - `05-local.conf`: this server's own `AllowUsers`, and `AllowTcpForwarding local` with `PermitOpen` when you pass `--permit-open`. Written by the script, don't edit it.
   - `11-rsa-size.conf`: `RequiredRSASize 3072`, only on OpenSSH 9.1 or later (Ubuntu 22.04's 8.9 doesn't know it).
4. Removes Diffie-Hellman group-exchange moduli shorter than 3072 bits from `/etc/ssh/moduli`, and makes an Ed25519 host key if there isn't one.
5. Runs `sshd -t`, then asks sshd for the settings it would **actually** use (`sshd -T`). If another file overrides one of the important ones, it names that file, puts everything back from the backup, and stops.
6. Reloads sshd (`systemctl reload ssh`): new connections get the new settings, your open session stays.
7. With `--ufw` and `--fail2ban`, sets those up.

### The settings

| Group | Settings | Why |
| --- | --- | --- |
| Authentication | `PermitRootLogin no`, `AuthenticationMethods publickey`, `PasswordAuthentication no`, `KbdInteractiveAuthentication no`, `PermitEmptyPasswords no`, `HostbasedAuthentication no`, `IgnoreRhosts yes` | Keys only, so password guessing can't work; nobody logs in as root, so every admin action goes through `sudo` and is logged under a name. |
| Who | `AllowUsers` (from `--user`) | Accounts that exist for services, or that you forgot, can't log in at all. |
| Brute force | `LoginGraceTime 30`, `MaxAuthTries 3`, `MaxStartups 10:30:60` | Fewer, shorter attempts per connection, and fewer unauthenticated connections at once. |
| Forwarding | `AllowTcpForwarding no`, `AllowAgentForwarding no`, `AllowStreamLocalForwarding no`, `X11Forwarding no`, `GatewayPorts no`, `PermitTunnel no` | A stolen key gives a shell, not a pivot into services bound to localhost or the private network. |
| Environment | `PermitUserEnvironment no`, `StrictModes yes` | Users can't set variables such as `LD_PRELOAD` for sshd; sshd ignores keys in files others can write. |
| Information | `DebianBanner no`, `UseDNS no` | The banner doesn't name the distribution; no reverse DNS lookups on login. |
| Idle sessions | `ClientAliveInterval 300`, `ClientAliveCountMax 2` | A dead client is dropped after 10 minutes. |
| Logging | `LogLevel VERBOSE` | Each login logs the fingerprint of the key used, so you can tell keys apart. |
| Host keys | `HostKey` Ed25519 and RSA only | No NIST ECDSA host key. |
| Key exchange | `KexAlgorithms -ecdh-sha2-*,diffie-hellman-group14-*,…` | No NIST curves and no 2048-bit groups; keeps Curve25519, the hybrid post-quantum ones (`sntrup761x25519`, and `mlkem768x25519` on OpenSSH 9.9+) and the 4096/8192-bit groups. |
| MACs | `MACs -*sha1*,umac-64*,…` | Only encrypt-then-MAC with at least 128 bits, no SHA-1. |
| RSA size | `RequiredRSASize 3072` (OpenSSH 9.1+) | No short RSA keys, for users or the host. |

The algorithm lines start with `-`, which **removes** algorithms from OpenSSH's defaults instead of listing the allowed ones. That keeps one file valid from OpenSSH 8.9 to the newest, and lets new, better algorithms in as OpenSSH adds them. Ciphers keep OpenSSH's defaults, which are all strong (ChaCha20-Poly1305 and AES-GCM/CTR).

See [`sshd_config(5)`](https://man.openbsd.org/sshd_config) for every setting.

## Why drop-in files, and why `05-` and `10-`

`/etc/ssh/sshd_config` on Ubuntu starts with `Include /etc/ssh/sshd_config.d/*.conf`, and **sshd keeps the first value it reads** for each setting. So:

- Settings in a drop-in **win over the main file**. Hardening edited into `sshd_config` itself can be silently undone by a drop-in: cloud images ship `50-cloud-init.conf` with `PasswordAuthentication yes`, for example. A low number puts these files first.
- `05-local.conf` sorts before `10-hardening.conf`, so the per-server forwarding settings override the generic `AllowTcpForwarding no`.
- A file that sorts **before** `05-` (such as `00-something.conf`), or a `Match` block in the main file, can still override them. That's what the `sshd -T` check in the script catches.

You don't need to undo earlier edits to `sshd_config`: the drop-ins override them.

## Verify

On the server, what sshd actually uses:

```bash
sudo sshd -T -C user=deploy,host=x,addr=203.0.113.1 | grep -Ei '^(permitrootlogin|passwordauth|kbdinteractive|authenticationmethods|allowusers|allowtcpforwarding|permitopen|kexalgorithms|macs) '
```

From your machine:

```bash
ssh -o PubkeyAuthentication=no deploy@<server>
```

must fail with `Permission denied (publickey)`, as must `ssh root@<server>`. For a full report of the algorithms the server offers, run [ssh-audit](https://github.com/jtesta/ssh-audit) from your machine:

```bash
pipx run ssh-audit <server>
```

## On a server that's already running

Run `install.sh` as above. Look at `ls /etc/ssh/sshd_config.d/` first: if the script stops because a file there overrides a setting, it names that file. Remove that file, or fix the setting in it, and run the script again.

If you had a `Match User deploy` block with `AllowTcpForwarding local` and `PermitOpen` at the end of `sshd_config` for a tunnel, pass the same destinations with `--permit-open` (the check fails otherwise, since a `Match` block applies after everything else), and you can delete the block.

### The host key fingerprint

The server stops offering its ECDSA host key. A client that only knows that key (in `~/.ssh/known_hosts`) says the host's key is of a different type and asks to trust the Ed25519 one. Check it before you answer yes, by comparing it with what the server says (from your open session):

```bash
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```

## Changing the SSH port

Moving SSH off port 22 cuts down log noise from scanners; it isn't a defense by itself. This repository doesn't do it, because it's easy to lock yourself out. If you want to:

1. Allow the new port first: in the provider's firewall and `sudo ufw allow 2222/tcp`.
2. Ubuntu 22.10 and later start sshd through `ssh.socket`, which decides the port, so set it there: `sudo systemctl edit ssh.socket` and add

   ```ini
   [Socket]
   ListenStream=
   ListenStream=2222
   ```

   then `sudo systemctl daemon-reload && sudo systemctl restart ssh.socket`. On older releases, put `Port 2222` in a new file, `/etc/ssh/sshd_config.d/04-port.conf`, and restart `ssh`.
3. Log in on the new port from a new terminal, then remove the old port's ufw rule.

With `ssh.socket`, sshd's own settings still say port 22, so `install.sh --ufw` would open 22 again: add the new port with `--allow 2222/tcp` and delete the 22 rule afterwards.

## Undo

```bash
sudo ./uninstall.sh
```

removes the three files, puts back the original `moduli` and reloads sshd. The backups stay in `/var/backups/ssh-hardening/`. ufw and fail2ban stay as they are; to undo them too:

```bash
sudo ufw disable
sudo rm /etc/fail2ban/jail.d/sshd.local && sudo systemctl restart fail2ban
```

## fail2ban and ufw

- See the bans with `sudo fail2ban-client status sshd`, and lift one with `sudo fail2ban-client set sshd unbanip <address>`.
- **Docker bypasses ufw:** ports a container publishes (`-p 8080:80`) are reachable even when ufw denies them, because Docker writes its own iptables rules. Publish container ports on `127.0.0.1` only (`-p 127.0.0.1:8080:80`) and put a reverse proxy in front.

## Troubleshooting

| You see | Cause |
| --- | --- |
| `Permission denied (publickey)` | Your key isn't in that user's `~/.ssh/authorized_keys`, the user isn't one of the `--user`s, or it's a short RSA key. The server says which in `sudo journalctl -u ssh -n 50`. |
| `channel 0: open failed: administratively prohibited` | A tunnel (`ssh -L`) to a destination `--permit-open` doesn't allow. Run `install.sh` again with it. |
| `no matching key exchange method found` | A very old client (or library) that only knows the removed algorithms. Update it. |
| The script says a setting "is 'yes', expected 'no'" | Another file overrides it; the message names it. See [Why drop-in files](#why-drop-in-files-and-why-05--and-10-). |

## Testing

[`test/run.sh`](test/run.sh) installs and uninstalls in a throwaway Ubuntu container, checks what `sshd -T` reports, the refusals and the rollback, and logs in against a real sshd. CI runs it on Ubuntu 22.04, 24.04 and 26.04, plus ShellCheck. Locally:

```bash
docker run --rm -v "$PWD:/repo:ro" ubuntu:24.04 /repo/test/run.sh
```

## References

- [`sshd_config(5)`](https://man.openbsd.org/sshd_config)
- [ssh-audit](https://github.com/jtesta/ssh-audit) and its [hardening guides](https://www.ssh-audit.com/hardening_guides.html)
- [SSH Hardening: Best Practices for Securing Your Server](https://linuxize.com/post/ssh-hardening-best-practices/) (Linuxize)
- [Ubuntu Server: OpenSSH server](https://documentation.ubuntu.com/server/how-to/security/openssh-server/)

## License

[MIT](LICENSE)

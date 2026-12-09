# 08 — Host prerequisites (`srv-lab-01`, 192.168.1.50)

Manual, one-time steps on the physical Debian 13 laptop **before** the first `make` target.
Ansible takes over from `make init-user` onwards.

Do this at the laptop's keyboard (or with console access). Several steps change SSH and network
settings, and a mistake can lock you out.

| Step | Where | Done by |
|---|---|---|
| 1. Install Debian 13 (minimal, SSH server, no desktop) | laptop | you |
| 2. Static IP `192.168.1.50` | laptop | you |
| 3. Temporarily enable SSH password login | laptop | you |
| 4. Install `sudo` and add your user to the `sudo` group | laptop | you |
| 5. Copy your public key from the workstation (WSL) | workstation | you |
| 6. Test key login and `sudo`, then disable password login | laptop | you |
| 7. Router: keep `.51`–`.65` out of the DHCP pool | router | you |
| 8. `make init-user`, `make host`, … | workstation | Ansible |

Examples use the personal user `alfredo` and the interface `enp3s0`. Adjust if yours differ
(`ip -br link` lists interface names).

## 1. Install Debian 13

- Minimal install: **SSH server** and **standard system utilities** only, no desktop.
- Create the user `alfredo` (the installer asks for it). Leave the root password set; you need it for step 4.
- Use the whole disk with LVM. `kvm_host` later expects free space for the 170 GB thin pool.

## 2. Static IP on the physical interface

Do this at the console. Changing the address over SSH drops the session.

```bash
su -                       # root
ip -br link                # note the wired interface, e.g. enp3s0
nano /etc/network/interfaces
```

```
auto lo
iface lo inet loopback

auto enp3s0
iface enp3s0 inet static
    address 192.168.1.50/24
    gateway 192.168.1.254
    dns-nameservers 1.1.1.1 8.8.8.8
```

Apply it and check:

```bash
systemctl restart networking
ip -br addr show enp3s0    # 192.168.1.50/24
ip route                   # default via 192.168.1.254
ping -c2 1.1.1.1 && ping -c2 deb.debian.org
```

If the installer left a DHCP client running (an old `.132` address remains on the interface):

```bash
dhcpcd -x enp3s0 2>/dev/null; ip addr flush dev enp3s0; ifdown enp3s0; ifup enp3s0
```

If the machine uses NetworkManager instead of `/etc/network/interfaces`, use `nmcli con mod <name>
ipv4.method manual ipv4.addresses 192.168.1.50/24 ipv4.gateway 192.168.1.254 ipv4.dns "1.1.1.1 8.8.8.8"`
and `nmcli con up <name>`.

`make host` later moves this address to the bridge `br0` (the VMs attach to it). That step is
automated, so don't create the bridge by hand.

## 3. Enable SSH with password (temporary)

Needed only so you can copy your key in step 5.

```bash
apt-get update && apt-get install -y openssh-server
printf 'PasswordAuthentication yes\n' > /etc/ssh/sshd_config.d/10-bootstrap.conf
systemctl restart ssh
systemctl is-active ssh
```

Debian's default already allows password login for normal users and blocks root with a password.
Keep it that way. Don't enable `PermitRootLogin`.

## 4. Install `sudo` and add your user to the group

Debian's minimal install may not include `sudo`. `make init-user` needs it on the server and
needs `alfredo` to be a sudoer.

```bash
su -                                       # root
apt-get update && apt-get install -y sudo
usermod -aG sudo alfredo
id alfredo                                 # must list the group "sudo"
```

Group membership applies on the next login. Log `alfredo` out and in again before testing.

Optional: `apt-get install -y python3` (Ansible needs it on the target; the `base` role installs it if missing,
but this makes the first run faster).

## 5. Copy your public key (from the workstation)

In WSL on the Windows workstation:

```bash
ls ~/.ssh/id_ed25519 ~/.ssh/id_ed25519.pub \
  || ssh-keygen -t ed25519 -C "alfredo@lab" -f ~/.ssh/id_ed25519
ssh-copy-id -i ~/.ssh/id_ed25519.pub alfredo@192.168.1.50
```

Enter the `alfredo` password once. The key ends up in `~alfredo/.ssh/authorized_keys`
(mode 600, directory 700). `make init-user` copies it to the `lab` account.

## 6. Test, then disable password login

Test **from a second terminal while the first session stays open**:

```bash
ssh -i ~/.ssh/id_ed25519 -o PasswordAuthentication=no alfredo@192.168.1.50 'whoami; sudo -v && echo sudo-ok'
```

Expected: `alfredo` and `sudo-ok`. Only then, on the laptop as root:

```bash
cat > /etc/ssh/sshd_config.d/10-bootstrap.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
EOF
sshd -t && systemctl restart ssh
```

Check that a password login is now refused:

```bash
ssh -o PubkeyAuthentication=no alfredo@192.168.1.50      # Permission denied (publickey)
```

If the key test failed, don't do this step: you would lock yourself out. Fix the key first.

The `hardening` role (run by `make host`) enforces the same policy again and restricts SSH to
`lab` and `alfredo` (`hardening_ssh_allow_users`), so this step only closes the gap until then.

## 7. Router

- Exclude `192.168.1.51`–`192.168.1.65` from the DHCP pool (VMs use static IPs; `.60`–`.65` are LoadBalancer IPs).
- Optional: reserve `.50` for the laptop's MAC as a second safety net.

## 8. Final check, then Ansible

```bash
ssh -i ~/.ssh/id_ed25519 alfredo@192.168.1.50 'ip -br addr show; sudo -n true && echo sudo-ok'
```

Then, from the workstation:

```bash
make deps
make init-user     # creates 'lab', copies your keys, NOPASSWD sudo
make host          # bridge br0, KVM, DNS, hardening (keep console access)
```

## Laptop-specific notes

- **Lid:** closing it suspends the machine. `make host` ignores the lid switch through a `logind` drop-in; before that, keep the lid open.
- **Power:** keep it plugged in. Battery-only runs will eventually suspend or shut down.
- **Wi-Fi:** unsupported. Use the wired port. The bridge needs it.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `sudo: command not found` in `make init-user` | step 4 not done |
| `alfredo is not in the sudoers file` | `usermod -aG sudo alfredo`, then log in again |
| `Permission denied (publickey)` | key not copied (step 5), or wrong permissions: `chmod 700 ~/.ssh; chmod 600 ~/.ssh/authorized_keys` |
| `Permission denied, please try again` with a password | `PasswordAuthentication` is already `no`; re-enable it from the console |
| SSH drops during `make host` | expected on the bridge switch; reconnect after ~60 s, or use the console |

# Inventory — fill this with real data during P0

No value below is a placeholder that the automation trusts: the roles read the
facts from the machines. This file exists so that the *decisions* are recorded
next to the hardware.

## srv-lab-01 (x86 hypervisor)

| Item | Value |
|---|---|
| CPU model | _pending_ |
| Cores / threads | 4 / _pending_ |
| Virtualization flags | _pending_ (`grep -Eo 'vmx\|svm' /proc/cpuinfo \| head -1`) |
| RAM | 8 GB |
| SSD (model, device) | _pending_ (`lsblk -o NAME,SIZE,MODEL,ROTA`) |
| HDD (model, device) | _pending_ |
| NIC | _pending_ (`ip -br link`) |
| UEFI or BIOS | _pending_ (`[ -d /sys/firmware/efi ] && echo uefi`) |
| Boot disk | _pending_ — must be the SSD |

## jetson-01

| Item | Value |
|---|---|
| `nvidia-jetpack` version | _pending_ (`dpkg-query -W nvidia-jetpack`) |
| L4T release | _pending_ (`cat /etc/nv_tegra_release`) |
| Kernel | _pending_ (`uname -r`) |
| CUDA | _pending_ (`nvcc --version`) |
| NVMe present | _pending_ (`lsblk`) |
| Power mode | `0` (MAXN_SUPER) after `make llm` |

## Network

| Item | Value | Status |
|---|---|---|
| LAN | 192.168.1.0/24 | fixed |
| Gateway | 192.168.1.254 | fixed |
| DHCP reservation .10 | srv-lab-01 | _pending_ |
| DHCP reservation .11 | k8s-cp-01 | _pending_ |
| DHCP reservation .12 | k8s-w-01 | _pending_ |
| DHCP reservation .20 | jetson-01 | _pending_ |
| DHCP pool excludes .30-.49 | | _pending_ |
| Tailscale tailnet | _pending_ (`tailscale status`) |

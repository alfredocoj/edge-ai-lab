# edge-ai-lab — Cloud-native platform lab + local LLM

Lab infrastructure for building and operating SaaS products, running on two heterogeneous nodes
(x86 + NVIDIA Jetson Orin Nano) with Kubernetes, GitOps, policy, observability, and an
OpenAI-compatible LLM gateway for OpenCode and similar tools.

**Status:** automation **implemented**; the only thing left before the first real run is the P0
verification checklist (real disk device names, JetPack version, DHCP reservations, Tailscale key).

---

## Design principle

> One Kubernetes cluster on x86, one dedicated inference server, one repository.

Everything that exists in the lab comes from two places:

1. **`ansible/`** — everything *host*-level: OS, kernel, KVM, VMs, Jetson runtime, k3s.
2. **`gitops/`** — everything *cluster*-level: Argo CD reconciles it; no manual `kubectl apply`.

## Target hardware and addressing

| Node | IP | Size | Role |
|---|---|---|---|
| `srv-lab-01` | `192.168.1.50` | 4 cores, 16 GB, 250 GB SSD + 1 TB HDD | KVM hypervisor, DNS, NFS |
| `k8s-cp-01` | `192.168.1.51` | 2 vCPU, 4 GB, 40 GB | k3s control plane |
| `k8s-w-01` | `192.168.1.52` | 2 vCPU, 4.5 GB, 80 GB | k3s worker |
| `k8s-w-02` | `192.168.1.53` | 2 vCPU, 4.5 GB, 80 GB | k3s worker |
| `jetson-01` | `192.168.1.70` | Jetson Orin Nano Super 8 GB | LLM inference (outside the cluster) |

LAN `192.168.1.0/24`, gateway `192.168.1.254`. LoadBalancer pool `.60`–`.65` (`.60` is the ingress,
`*.lab.internal`). `.54`–`.59` are spare.

## Repository layout

```
ansible/
  ansible.cfg                  defaults (inventory, roles, pipelining)
  requirements.yml             collections: general, libvirt, posix, kubernetes
  inventory/hosts.yml          srv-lab-01, k8s-cp-01, k8s-w-01, jetson-01
  inventory/group_vars/        network, versions, VM definitions, cluster, jetson
  playbooks/                   site (P1), vm_provision (P2), k8s (P2-P3),
                               jetson (P6), bootstrap, destroy
  roles/
    base hardening kvm_host nfs_server dns tailscale     host layer
    vm_provision                                         cloud-init + virt-install
    k3s_server k3s_agent cilium gitops_bootstrap         cluster layer
    jetson_base llm_runtime                              inference layer
gitops/
  clusters/lab/apps.yaml       app-of-apps: 21 Argo CD Applications, ordered by sync-wave
  platform/                    cert-manager CA, External Secrets store, Kyverno policies, ingresses
  apps/                        data, messaging, kafka, identity, ai, demo
scripts/
  verify.sh                    read-only acceptance checklist
  smoke.sh                     protocol-level test of every service, from inside a pod
  llm-key.sh                   create a LiteLLM virtual key
docs/                          plan, ADRs, architecture, LLM, platform, security, roadmap, runbooks
```

## What is provisioned

**Host (`srv-lab-01`)** — Debian 13 minimal, zram, chrony, unattended security upgrades,
key-only SSH, nftables default-deny, fail2ban, auditd, KVM/libvirt with a `br0` bridge, NFS export
on the HDD, dnsmasq wildcard DNS for `*.lab.internal`, Tailscale.

**Cluster (2 k3s nodes)** — Cilium (kube-proxy replacement, LB IPAM, L2 announcements, Hubble),
Argo CD app-of-apps, cert-manager with a local root CA, Traefik, Kyverno (11 policies +
namespace baseline generation), External Secrets Operator, VictoriaMetrics + Grafana, OpenCost.

**Platform services** — MinIO (S3), CloudNativePG (Postgres 17), Valkey (Redis), Strimzi Kafka
(KRaft), ElasticMQ (SQS), Mailpit (SMTP), ntfy (push), Keycloak (OIDC), LiteLLM (OpenAI API).

**Jetson** — JetPack baseline (no desktop, MAXN_SUPER + `jetson_clocks`), llama.cpp built from
source with CUDA `sm_87`, GGUF model with checksum verification, `llama-server` as a systemd unit,
a LAN-only firewall (iptables, because the Tegra kernel has no nft conntrack) allowing `:8080` only from `k8s-w-01` (and `srv-lab-01` for smoke tests).

## Prerequisites

| Requirement | Why |
|---|---|
| Ansible 2.17+ and `make` in Linux/WSL/macOS (no native Windows support) | runs everything |
| `~/.ssh/id_ed25519` and `id_ed25519.pub` inside that environment, with the public key in `authorized_keys` on `.50` | SSH to hosts and VMs |
| Your user (`alfredo`) can SSH to `.50` with that key and use `sudo` (static IP, `sudo` installed, key copied: see [`docs/08-host-prerequisites.md`](docs/08-host-prerequisites.md)) | `make init-user` |
| `.51`–`.65` excluded from the router's DHCP pool | static IPs |
| Physical or remote console on `.50` | the bridge switch can drop SSH |
| [argocd-umbrella-chart](https://github.com/alfredocoj/argocd-umbrella-chart) pushed with `charts/lab-root` | Argo CD reads from git |

## Getting started

```bash
make deps          # Ansible collections
make check         # syntax-check the playbooks
make init-user     # once: create the 'lab' account and copy your public keys to it
make host          # P1: static IP on br0, KVM, NFS, DNS
make vms           # P2: three VMs via cloud-init
make k8s           # P3: k3s, Cilium, Argo CD, root application
make kubeconfig    # ~/.kube/lab
make verify
```

`make bootstrap` runs `host`, `vms` and `k8s` in one go.

Until the umbrella branch is merged into `main`, point the bootstrap at it:
`cd ansible && ANSIBLE_CONFIG=$PWD/ansible.cfg ansible-playbook playbooks/k8s.yml -e gitops_revision=feat/lab-bootstrap`

## Day-to-day management

| Task | Command or URL |
|---|---|
| VMs | `make vm-list`, `vm-start`, `vm-stop`, `vm-console` (`NAME=...`) |
| Cluster in a terminal | `k9s`, `kubectl`, `argocd` on `k8s-cp-01` (`sudo -i`) |
| Argo CD | `https://argocd.lab.internal`, `make argocd-password` |
| Headlamp | `https://headlamp.lab.internal`, `make headlamp-token [ROLE=admin]` |
| Grafana | `https://grafana.lab.internal` |
| Add or remove a service | set `enabled` in the umbrella repo's `charts/lab-root/values.yaml`, then push |

`*.lab.internal` resolves only if your workstation uses `192.168.1.50` as DNS.

`gitops/` in this repository is superseded by the umbrella repository and is no longer applied.

## Documentation

| Doc | Content |
|---|---|
| [`docs/00-plan.md`](docs/00-plan.md) | Executive plan, scope, phases, risks, acceptance criteria |
| [`docs/01-decisions.md`](docs/01-decisions.md) | ADRs: OS, hypervisor, K8s distro, CNI, storage, observability, GitOps |
| [`docs/02-architecture.md`](docs/02-architecture.md) | Topology, inventory, IPs, DNS, ports, memory budget, storage |
| [`docs/03-llm.md`](docs/03-llm.md) | Jetson 8 GB reality, model matrix, llama.cpp, LiteLLM, OpenCode |
| [`docs/04-platform.md`](docs/04-platform.md) | "Cloud provider" service catalog (S3, DB, Redis, Kafka, SMS, push, email, auth) |
| [`docs/05-security.md`](docs/05-security.md) | Kyverno, Pod Security, NetworkPolicy, supply chain, secrets |
| [`docs/06-roadmap.md`](docs/06-roadmap.md) | Phases P0–P8 with tasks and acceptance criteria |
| [`docs/07-operations.md`](docs/07-operations.md) | Runbooks: backup, restore, upgrade, troubleshooting, cost |
| [`docs/08-host-prerequisites.md`](docs/08-host-prerequisites.md) | Manual setup of `.50` before Ansible: static IP, SSH, sudo, key, password off |
| [`docs/inventory.md`](docs/inventory.md) | P0 worksheet — fill with the real hardware facts |

## Stack (100% open source)

`Debian 13` · `KVM/libvirt` · `k3s (3 nodes)` · `Cilium` · `Argo CD` · `Kyverno` · `Traefik` ·
`cert-manager` · `VictoriaMetrics + Grafana` · `OpenCost` · `MinIO` · `CloudNativePG` · `Valkey` ·
`Strimzi (Kafka)` · `ElasticMQ` · `Mailpit` · `ntfy` · `Keycloak` · `LiteLLM` · `llama.cpp`

## Known limits

- **Never let the 170 GB thin pool pass 95%** — at 100% running VMs corrupt. Alerts fire at 80%.
- The 1 TB HDD is a **single disk**: it holds MinIO data *and* the local restic copy. Keep an
  external copy (USB/NAS/B2) for anything you would be sad to lose.
- `local-path` PVCs die with `k8s-w-01`. The lab is rebuildable by design; back up what matters.
- Kyverno policies start in `Audit` for application namespaces and `Enforce` for the critical ones
  (privileged, seccomp, capabilities). Flip to `Enforce` in P7 after reading the PolicyReports.

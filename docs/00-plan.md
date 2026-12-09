# Plan — Cloud-native platform lab + local LLM

> Version 1.2 · Scope locked · Automation implemented; P0 verification pending.

## 1. Objective

Build a **reproducible** lab that:

1. Provisions two heterogeneous servers (x86 + Jetson ARM64/GPU) with Ansible, from OS to Kubernetes.
2. Operates **one Kubernetes cluster**, parameterized, with GitOps, policy, and observability.
3. Exposes an **OpenAI-compatible LLM gateway** consumable by OpenCode and any market SDK.
4. Emulates the cloud services needed to build SaaS: object storage (S3), relational database,
   cache, streaming, queue, email, SMS, push, and identity.

## 2. Explicit non-goals

| Out of scope | Reason |
|---|---|
| Control-plane HA (3 CPs) | 8 GB of RAM on the x86 node cannot host it; single-CP k3s with SQLite is the right trade-off |
| Real multi-tenancy / tenant isolation | Development lab; namespaces + quotas are enough |
| Public internet exposure | Access through Tailscale; internal TLS with a private CA |
| Dedicated GPU on the x86 node | No slot/power/budget; the Jetson is the only accelerator |
| Replacing real cloud services in production | The lab **emulates** API contracts, not SLAs |

## 3. Central constraint: 8 GB of RAM on the x86 node

This is the fact that drives the entire architecture. Real numbers, not theoretical ones:

```
srv-lab-01 — 8 GB total
├── Debian 13 host + libvirtd + zram .......... 0.8–1.2 GB
├── VM k8s-cp-01 (1 vCPU / 2.5 GB) ............ 1.9 GB used
│     k3s server 0.9 · Argo CD 0.35 · Kyverno 0.3 · cert-manager 0.15 · Traefik 0.1 · DNS 0.05
└── VM k8s-w-01  (3 vCPU / 4.0 GB) ............ 3.6 GB used
      MinIO 0.35 · Postgres 0.5 · Kafka 1.0 · Valkey 0.15 · Keycloak 0.7 · LiteLLM 0.3
      VictoriaMetrics 0.35 · Grafana 0.2 · Mailpit/ntfy/ElasticMQ 0.2 · headroom 0.85
```

**Assumed consequences:**

- **Lean profile is mandatory**: memory limits on *every* workload, calibrated `requests`,
  2 GB `zram` on the host and `vm.swappiness=100` inside the guests.
- No full logging stack by default (Loki is an optional module, 5 GB PVC).
- No `kube-prometheus-stack` (≈1.5 GB); we use **VictoriaMetrics k8s-stack** (≈400 MB).
- No service mesh (Istio/Linkerd). Native NetworkPolicy + Kyverno cover the need.
- No Longhorn/Ceph. Storage = `local-path` + NFS subdir provisioner.

**#1 ROI recommendation:** upgrade `srv-lab-01` to 32 GB (2×16 GB). It is cheap and removes ~70%
of the trade-offs above. The plan works with 8 GB, but with tight margins.

## 4. Architecture in one sentence

> A **2-node k3s** cluster on x86 (control plane + worker in VMs), provisioned by **Ansible**,
> reconciled by **Argo CD**, protected by **Kyverno**, observed by
> **VictoriaMetrics/Grafana/OpenCost**, with a catalog of "emulated cloud" services and a
> **LiteLLM** in the cluster pointing at the Jetson's **bare-metal llama.cpp**.

Details in [`02-architecture.md`](02-architecture.md).

## 5. Deliverables

| # | Deliverable | Where |
|---|---|---|
| 1 | Idempotent Ansible repo, parameterized inventory, secrets via SOPS/age | `ansible/` |
| 2 | GitOps repo, app-of-apps, Kustomize per environment | `gitops/` |
| 3 | 2-node k3s cluster (cp + worker in VM), storage classes | cluster `lab` |
| 4 | Core platform: Argo CD, Kyverno, Traefik, cert-manager, External Secrets | `gitops/apps/core` |
| 5 | Observability + alerts to ntfy/email + cost per namespace | `gitops/apps/observability` |
| 6 | SaaS catalog: MinIO, CloudNativePG, Valkey, Strimzi, ElasticMQ, Mailpit, ntfy, Keycloak | `gitops/apps/data` |
| 7 | LLM: bare-metal llama.cpp on the Jetson (Ansible) + LiteLLM in the cluster + OpenCode config + Langfuse | `ansible/roles/llm_runtime` + `gitops/apps/ai` |
| 8 | Security: 12 Kyverno policies, restricted PSS, default-deny, Trivy, cosign | `gitops/apps/security` |
| 9 | Tested backup/restore (Velero + restic) and runbooks | `docs/07-operations.md` |
| 10 | Single `Makefile`: `make bootstrap`, `make verify`, `make destroy` | repo root |

## 6. Decisions already made (summary; rationale in `01-decisions.md`)

| Topic | Decision | Rejected alternative |
|---|---|---|
| x86 OS | **Debian 13 (Trixie) minimal** | Ubuntu Server (noise), Proxmox (appliance) |
| Hypervisor | **KVM + libvirt + cloud-init** (optional Cockpit UI) | Proxmox VE, XCP-ng, VirtualBox |
| Jetson OS | **JetPack 7.2.x / Ubuntu 24.04** (L4T 39.2) | JetPack 6.2 (support ends 2027) |
| Kubernetes | **k3s, 2 nodes (x86)** — Jetson outside the cluster | Talos (no Jetson), kubeadm (heavy), MicroK8s |
| CNI | **Cilium** (real NetworkPolicy + Hubble) | Flannel (silently ignores NetworkPolicy) |
| GitOps | **Argo CD** app-of-apps | Flux, Rancher Fleet |
| Ingress | **Traefik** (built into k3s) | NGINX Ingress, Cilium Gateway |
| Storage | **local-path** + **NFS subdir** on the 1 TB HDD | Longhorn (needs 3 disks), Ceph (not viable) |
| Metrics | **VictoriaMetrics k8s-stack** | Prometheus stack (2.5× more RAM) |
| LLM runtime | **bare-metal llama.cpp (systemd) for sm_87** | vLLM (pre-allocates VRAM, too heavy for 8 GB), Ollama (2× slower) |
| LLM gateway | **LiteLLM Proxy** | OpenRouter (not local), Portkey (SaaS), Kong AI GW (heavy) |
| Remote access | **Tailscale** | Raw WireGuard (more maintenance) |
| Backups | **restic/Velero** to HDD + external copy | Cluster-internal only (circular) |

## 7. Phases (details and acceptance in `06-roadmap.md`)

| Phase | Deliverable | Effort |
|---|---|---|
| P0 | Discovery: hardware, firmware, IPs, DNS, locked decisions | 0.5 d |
| P1 | `srv-lab-01`: Debian + hardening + KVM + bridge + zram | 1 d |
| P2 | VMs + k3s cluster (cp + worker) + Cilium + storage | 1 d |
| P3 | GitOps + core (Argo CD, Kyverno, Traefik, cert-manager, ESO) | 1 d |
| P4 | Observability + OpenCost + alerts | 0.5 d |
| P5 | SaaS catalog (MinIO, CNPG, Valkey, Kafka, queues, mail, push, Keycloak) | 1.5 d |
| P6 | LLM: JetPack, llama.cpp (Ansible), LiteLLM, OpenCode, Langfuse | 1 d |
| P7 | Security: Trivy, cosign, policies to `Enforce`, NetworkPolicy | 1 d |
| P8 | Backup/DR, Forgejo + CI, runbooks, `make verify` | 1 d |
| | **Total** | **≈ 8.5 days** |

## 8. Risks and mitigations

| # | Risk | Prob. | Impact | Mitigation |
|---|---|---|---|---|
| R1 | Insufficient x86 RAM → OOMKill and instability | High | High | Lean profile, mandatory limits, zram, upgrade to 32 GB |
| R2 | Jetson 8 GB **cannot** run `gpt-oss-20b` (needs 16 GB) | Certain | Medium | Default model Qwen 4B/9B Q4; gpt-oss only via unusable offload (see `03-llm.md`) |
| R3 | LLM outside the cluster → not reconciled by Argo CD | Certain | Medium | Declarative Ansible role `llm_runtime` (unit + `models.yaml` versioned) + Service + pinned `Endpoints` keeps the internal contract; moving to a pod is a one-line change |
| R4 | Kafka consumes too much RAM | Medium | Medium | 1 KRaft broker, 1 GB heap, 6 h retention; NATS JetStream as plan B |
| R5 | No real SMS gateway | Certain | Low | Jasmin + SMPPSim locally; abstraction layer swaps to Twilio without app changes |
| R6 | Backup inside the cluster itself (circular) | Medium | High | Mandatory external target (USB/NAS/B2); HDD is only the fast local copy |
| R7 | JetPack 7.2 requires firmware ≥ 36 and NVMe (no SD image) | Medium | Medium | Verify at P0; ISO install from USB stick |
| R8 | Single control plane = downtime window during upgrades | Certain | Low | Acceptable in a lab; VM snapshot before every upgrade |
| R9 | Licenses: MinIO is AGPLv3, Redpanda is BSL | Medium | Low | MinIO accepted (internal use); Redpanda **rejected**; LocalStack **rejected** (license) |
| R10 | Jetson unavailable (crash/power) breaks the AI | Medium | Medium | LiteLLM fallback to a smaller local model and, optionally, an external provider |
| R11 | 250 GB SSD is small: VM disks + images can fill it | Medium | High | 170 GB thin pool, prune images weekly, alert at 80%, MinIO data on the HDD |

## 9. Confirmed facts (P0 inputs)

| Item | Confirmed | Action |
|---|---|---|
| x86 disks | **250 GB SSD + 1 TB HDD** | SSD → OS + thin pool for VMs; HDD → NFS + backups + model/ISO cache |
| x86 RAM | 8 GB | Lean profile; 32 GB upgrade tracked as the top improvement |
| Jetson | Newly purchased; JetPack version unknown | Verify with `dpkg-query -W nvidia-jetpack` and `/etc/nv_tegra_release`; flash 7.2.x if needed |
| Jetson storage | NVMe assumed (required) | Verify with `lsblk`; without NVMe the plan degrades badly (models on microSD) |
| LAN | `192.168.1.0/24`, gateway **`192.168.1.254`** | Create reservations below |
| DHCP | Fully automatic, reservations possible | Reserve `.10 .11 .12 .70`; keep `.30–.49` out of the DHCP pool |
| Remote access | **Tailscale** accepted | Install on host + workstation; k3s API reachable over tailnet |

**Remaining P0 tasks (verification only, no decisions):**

1. Confirm disk device names (`lsblk -o NAME,SIZE,MODEL,ROTA`) and that the HDD is not the boot disk.
2. Confirm the Jetson's JetPack/L4T version and NVMe presence.
3. Create the four DHCP reservations and exclude the LoadBalancer pool.
4. Install Tailscale and record the tailnet name in `group_vars`.

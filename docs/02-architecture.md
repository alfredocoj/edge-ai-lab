# Architecture, inventory and sizing

## 1. Topology

```mermaid
flowchart TB
  subgraph LAN["LAN 192.168.1.0/24 · gw .254 · internal DNS · private CA TLS · Tailscale"]
    U["Workstation / OpenCode"]

    subgraph SRV["srv-lab-01 · x86_64 · 4c/8GB · Debian 13 · 250GB SSD + 1TB HDD"]
      H["Host: KVM/libvirt + NFS (HDD) + dnsmasq + zram"]
      CP["VM k8s-cp-01 · 1 vCPU / 2.5 GB<br/>k3s server · Argo CD · Kyverno<br/>cert-manager · Cilium"]
      W["VM k8s-w-01 · 3 vCPU / 4 GB<br/>LiteLLM · MinIO · Postgres · Valkey<br/>Kafka · Keycloak · Grafana · OpenCost"]
      H --> CP
      H --> W
    end

    subgraph JET["jetson-01 · ARM64 · 8 GB · GPU sm_87 · OUTSIDE the cluster"]
      A["JetPack 7.2 + llama-server (systemd)"]
      L["Qwen 3.5 9B Q4_K_M · 8k ctx"]
      A --> L
    end
  end

  U -->|"HTTPS *.lab.internal / Tailscale"| CP
  U -->|HTTPS| W
  CP <-->|"API 6443 · Cilium"| W
  W -->|"HTTP :8080 /v1"| A
```

**Single 2-node cluster (x86).** With ~6.5 GB usable across the VMs, a second cluster would only
add control-plane overhead. Isolation is by namespace + NetworkPolicy + ResourceQuota.

**Jetson outside the cluster (ADR-012).** It is an *inference endpoint*, not a node: it gains
~450 MB for the model and removes all GPU-in-Kubernetes complexity on Tegra. The network contract
is stabilized by a selectorless Service with pinned `Endpoints` (`llama.ai.svc` →
`192.168.1.20:8080`), so applications never
know (or care) where the model runs.

## 2. Inventory

| Host | Role | vCPU | RAM | Storage | IP |
|---|---|---|---|---|---|
| `srv-lab-01` | hypervisor | 4 | 8 GB | 250 GB SSD + 1 TB HDD | `.10` |
| `k8s-cp-01` | k3s server | 1 | 2.5 GB | 40 GB qcow2 (SSD) | `.11` |
| `k8s-w-01` | k3s agent | 3 | 4 GB | 120 GB qcow2 (SSD) | `.12` |
| `jetson-01` | inference (outside the cluster) | 6 | 8 GB | NVMe (≥ 512 GB) | `.20` |

> CPU: `cp` with 1 vCPU (idle control plane) and `w` with 3 vCPU — the worker runs everything that
> matters. `cpu mode=host-passthrough`, no overcommit. 4 vCPU total = 4 physical threads.

## 3. Network and DNS

| Item | Value |
|---|---|
| LAN | `192.168.1.0/24` (`lab_network` in `group_vars`) |
| Gateway | **`192.168.1.254`** |
| Bridge | `br0` on the host, `192.168.1.10/24` |
| DHCP | Router-managed; reservations for `.10 .11 .12 .20`; **pool `.30–.49` excluded** |
| Internal DNS | `dnsmasq` on the host (`192.168.1.10:53`) + CoreDNS `forward` |
| Ingress VIP | `192.168.1.30` (Cilium LB IPAM / L2 announcement) |
| LoadBalancer pool | `192.168.1.30–192.168.1.49` |
| Domain | `lab.internal` (wildcard `*.lab.internal → .30`) |
| TLS | `cert-manager` + `ClusterIssuer lab-ca` (local root CA, distributed to devices) |
| Remote access | **Tailscale** on host, Jetson and workstation (ADR-013) |

**DHCP reservations to create before P1:**

| IP | MAC target | Device |
|---|---|---|
| `192.168.1.10` | srv-lab-01 NIC | hypervisor + DNS |
| `192.168.1.11` | k8s-cp-01 (libvirt MAC fixed in `vms.yml`) | control plane |
| `192.168.1.12` | k8s-w-01 (libvirt MAC fixed in `vms.yml`) | worker |
| `192.168.1.20` | jetson-01 | inference |

Fixed libvirt MAC addresses matter: with reservations keyed on MAC, a recreated VM keeps the same
IP. They are declared once in `ansible/group_vars/all/vms.yml`.

### Hostnames

| Hostname | Service | Port |
|---|---|---|
| `argocd.lab.internal` | Argo CD | 443 |
| `grafana.lab.internal` | Grafana | 443 |
| `hubble.lab.internal` | Cilium Hubble UI | 443 |
| `s3.lab.internal` | MinIO API | 9000 / console 9001 |
| `pg.lab.internal` | CloudNativePG (rw) | 5432 |
| `cache.lab.internal` | Valkey | 6379 |
| `kafka.lab.internal` | Strimzi bootstrap | 9092 |
| `sqs.lab.internal` | ElasticMQ (SQS API) | 9324 |
| `smtp.lab.internal` | Mailpit SMTP / UI | 1025 / 8025 |
| `ntfy.lab.internal` | ntfy (push) | 443 |
| `auth.lab.internal` | Keycloak | 443 |
| `llm.lab.internal` | LiteLLM `/v1` | 443 |
| `langfuse.lab.internal` | Langfuse (LLM tracing) | 443 |
| `git.lab.internal` | Forgejo + registry | 443 |
| `registry.lab.internal` | OCI registry | 443 |

## 4. Ports and flows

| Source → Destination | Port | Why |
|---|---|---|
| workstation → VIP | 443 | every UI/API |
| workstation → `srv-lab-01` / `jetson-01` | 22 | Ansible (SSH) |
| `cp-01` ↔ `w-01` | 6443/tcp | k3s API |
| agents → `cp-01` | 10250/tcp | kubelet |
| `w-01` → `jetson-01` | 8080/tcp | LiteLLM → llama.cpp (explicit egress policy) |
| host → internet | 443 | image pulls, apt |
| Prometheus/OpenCost → nodes | 9100, 10250 | metrics |
| tailnet → `srv-lab-01` | 6443, 443 | kubectl and UIs over Tailscale |

The Jetson is **not** part of the pod network: only 22 (Ansible) and 8080 (inference). No 6443, no
VXLAN, no kubelet. That reduces attack surface and network noise.

## 5. Memory budget (the most important document in this repo)

### `srv-lab-01` — 8 GB

| Consumer | Request | Limit |
|---|---|---|
| Host (Debian, libvirtd, dnsmasq, NFS, zram) | — | 1.2 GB |
| VM `k8s-cp-01` (libvirt reservation) | 2.5 GB | 2.5 GB |
| VM `k8s-w-01` (libvirt reservation) | 4.0 GB | 4.0 GB |
| **Total** | **7.7 GB** | — |
| zram swap | 2 GB compressed (~4 GB logical) | — |

Inside `k8s-w-01` (4 GB):

| Workload | Limit |
|---|---|
| Kafka (Strimzi, 1 KRaft broker) | 1.0 GB |
| Keycloak | 0.7 GB |
| PostgreSQL (CNPG) | 0.5 GB |
| MinIO | 0.35 GB |
| VictoriaMetrics `vmsingle` | 0.35 GB |
| LiteLLM | 0.3 GB |
| Grafana | 0.2 GB |
| Valkey | 0.15 GB |
| Mailpit + ntfy + ElasticMQ + Alertmanager | 0.2 GB |
| system + DaemonSets (Cilium, node-exporter) | 0.45 GB |
| **headroom** | **0.8 GB** |

> If something blows up: `kubectl top pod -A --sort-by=memory` and the runbook
> `docs/07-operations.md#oom`.

### `jetson-01` — 7.4 GiB usable (bare metal, no k3s)

| Consumer | Usage |
|---|---|
| Ubuntu 24.04 minimal (no `gdm3`, no snap) | 0.50 GB |
| `llama-server` (systemd) + CUDA runtime | 0.15 GB |
| **Qwen 3.5 9B Q4_K_M + 8k ctx** (KV in `q8_0`) | 5.0 GB |
| page cache / headroom | 1.75 GB |

Direct comparison with the "pod in the cluster" alternative:

| Scenario | Overhead | Possible model | Context |
|---|---|---|---|
| Outside the cluster (chosen) | 0.65 GB | 9B Q4_K_M | 8k |
| As a k3s node | 1.10 GB | 9B Q4_K_M | 4k (at the limit) |
| As a k3s node | 1.10 GB | 4B Q4_K_M | 16k |

**That is why the Jetson stayed out.** 450 MB = double the context or move from 4B to 9B.

## 6. Storage

| Path | Use | Size | Backing |
|---|---|---|---|
| `vg_lab/vmthin` | VM disks (thin) | 170 GB | SSD |
| `/var/lib/libvirt/images` | cloud images, ISOs | 20 GB | SSD |
| `/srv/nfs/k8s` | RWX PVCs + MinIO data | 500 GB | HDD |
| `/srv/backup` | restic repository (local copy) | 450 GB | HDD |

| PVC | Size | Storage class | Why |
|---|---|---|---|
| MinIO | 400 GB | `nfs-rwx` | Object storage needs space, not latency |
| PostgreSQL | 15 GB | `local-path` | Latency matters (fsync) |
| Kafka | 10 GB | `local-path` | Sequential write throughput |
| VictoriaMetrics | 8 GB | `local-path` | Random IO on the WAL |
| Forgejo | 10 GB | `local-path` | Git objects |
| Langfuse | 5 GB | `local-path` | Postgres-backed |
| Loki (optional) | 5 GB | `nfs-rwx` | Append-only logs |

The HDD is a **single device**: a disk failure loses everything on it. It holds the *fast local
copy* of backups; the authoritative copy must be external (USB/NAS/B2), per R6.

## 7. Namespaces (the platform contract)

```
platform/         argocd, kyverno, cert-manager, cilium, external-secrets, traefik
observability/    victoriametrics, grafana, alertmanager, opencost, trivy-system
data/             minio, postgres, valkey, kafka, elasticmq
messaging/        mailpit, ntfy
identity/         keycloak
ai/               litellm (+ llama Service/Endpoints to the Jetson)
security/         trivy, cosign-policy
apps/             <- your SaaS projects (one namespace per app)
```

Every new namespace under `apps/*` automatically receives, via Kyverno `generate`:
`ResourceQuota`, `LimitRange`, default-deny `NetworkPolicy`, and standard labels.

## 8. Versioning

Every version (k3s, charts, images, models) lives in exactly one place:

```
ansible/group_vars/all/versions.yml     # k3s, jetpack, llama.cpp commit
ansible/group_vars/jetson.yml           # GGUF models, quantization, hashes, flags
gitops/clusters/lab/kustomization.yaml  # platform image tags
gitops/apps/*/kustomization.yaml        # per component
```

Rule: **no `latest` tag**. Kyverno blocks it (see `05-security.md`).

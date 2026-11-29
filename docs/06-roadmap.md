# Implementation roadmap

Each phase ends with a **verifiable acceptance criterion** (`make verify` covers most of them).
No phase starts before the previous one is green.

---

## P0 — Discovery (0.5 d)

**Tasks**
- Inventory hardware: CPU (`vmx`/`svm` flags), RAM, disks (`lsblk -o NAME,SIZE,MODEL,ROTA`), NIC, UEFI.
- Confirm which device is the 250 GB SSD and which is the 1 TB HDD; confirm the HDD is not the boot disk.
- Verify the Jetson: `dpkg-query -W nvidia-jetpack`, `cat /etc/nv_tegra_release`, `lsblk` (NVMe?).
- Create the four DHCP reservations (`.10 .11 .12 .20`) and exclude `.30–.49` from the pool.
- Install Tailscale and record the tailnet name.
- Freeze versions in `ansible/group_vars/all/versions.yml`.

**Acceptance**
- [ ] `docs/inventory.md` filled with real data (not assumed).
- [ ] Disk layout approved; SSD/HDD roles confirmed.
- [ ] `nvidia-jetpack` version recorded; decision on flashing 7.2.x documented.
- [ ] Four reservations visible in the router; `.30–.49` out of the DHCP pool.
- [ ] `tailscale status` shows the host with a stable MagicDNS name.

---

## P1 — `srv-lab-01` (1 d)

**Tasks**
- Install Debian 13 minimal on the SSD; LVM: `vg_lab` → `vmthin` (170 GB), root (30 GB), swap.
- Mount the HDD at `/srv` (ext4) with `nofail`; create `/srv/nfs/k8s` and `/srv/backup`.
- Role `base`: timezone, chrony, locales, `zram-tools` (2 GB), `unattended-upgrades`,
  `qemu-guest-agent`, `nfs-kernel-server`, `dnsmasq`.
- Role `hardening`: key-only SSH, `nftables` default-deny (22/53/80/443/6443 from LAN + tailnet),
  `fail2ban`, `auditd`, `sysctl` (ip_forward, swappiness, `vm.max_map_count`).
- Role `kvm_host`: `qemu-kvm`, `libvirt`, `virtinst`, bridge `br0`, image pool,
  `cpu mode=host-passthrough`.
- Install Tailscale on the host; advertise `192.168.1.0/24` only if you need to reach the Jetson
  from outside the LAN.
- (Optional) `cockpit` + `cockpit-machines` behind a systemd socket.

**Acceptance**
- [ ] `ansible-playbook site.yml --check` reports no changes on the second run (idempotency).
- [ ] `virsh net-list` shows `br0` active; SSH works with a key only.
- [ ] `free -m` shows the host under 1.2 GB; zram active; `/srv` mounted from the HDD.
- [ ] External `nmap`: only 22/53/80/443 open.
- [ ] `smartctl -a` on both disks reports healthy.

---

## P2 — VMs + k3s cluster (1 d)

**Tasks**
- `vm_provision`: `k8s-cp-01` (1 vCPU/2.5 GB/40 GB) and `k8s-w-01` (3 vCPU/4 GB/120 GB)
  via `virt-install` + cloud-init (user, SSH key, static IP, hostname, fixed MAC).
- `k3s_server`: install k3s with `--flannel-backend=none`, `--disable-kube-proxy`,
  `--disable-network-policy`, `--write-kubeconfig-mode 644`, `--tls-san` for the VIP, DNS and
  tailnet name.
- `k3s_agent`: `w-01`. The Jetson does **not** join the cluster (ADR-012) — role `llm_runtime`
  configures it later.
- Cilium via Helm (`kubeProxyReplacement=true`, `l2announcements`, LB IPAM `192.168.1.30-49`).
- Storage: `local-path` (default) + `nfs-subdir` (`/srv/nfs/k8s`).

**Acceptance**
- [ ] `kubectl get nodes -o wide` → **2 nodes** `Ready`, both `amd64`.
- [ ] `kubectl run nettest --image=nicolaka/netshoot -- curl -s http://kubernetes.default` OK.
- [ ] A pod in `w-01` reaches `http://192.168.1.20:8080` (or gets a clean connection refused before
      the LLM exists — proving routing works).
- [ ] `kubectl get netpol -A` works and a default-deny policy actually blocks traffic.
- [ ] `local-path` PVC and NFS `ReadWriteMany` PVC both mount and persist across pod restarts.
- [ ] `kubectl get svc` shows an `EXTERNAL-IP` from the pool.

---

## P3 — GitOps + core (1 d)

**Tasks**
- Bootstrap Argo CD (Helm) and apply the root `Application` (`gitops/clusters/lab`).
- `cert-manager` + `ClusterIssuer lab-ca` (root CA generated and exported for device trust stores).
- `Traefik` with headers middleware, rate limit, and HTTPS redirect.
- `Kyverno` (all 12 resources in `Audit`).
- `External Secrets Operator` + `ClusterSecretStore`.
- `metrics-server` (already in k3s) + `priorityClass` for platform components.

**Acceptance**
- [ ] `argocd app list` → all `Synced/Healthy`.
- [ ] `https://argocd.lab.internal` with a certificate valid under the lab CA.
- [ ] `kubectl get clusterpolicy` → 12 policies with visible violation reports.
- [ ] `git revert` of a test commit is reconciled in < 3 min.

---

## P4 — Observability + cost (0.5 d)

**Tasks**
- `victoria-metrics-k8s-stack` (15 d retention), dashboards for node, namespace, pod, API server.
- `Alertmanager` → ntfy (`platform-alerts`) and email (Mailpit).
- Minimum alerts: node `NotReady`, memory > 85%, disk > 80%, pod `CrashLoopBackOff`,
  PVC > 85%, certificate expiring, `OOMKilled`, failing Job.
- `OpenCost` with custom pricing (hardware cost/hour) → per-namespace dashboard.
- `Cilium Hubble` UI.

**Acceptance**
- [ ] `https://grafana.lab.internal` with 6 code-provisioned dashboards.
- [ ] Kill a pod on purpose → alert arrives on the phone via ntfy in < 2 min.
- [ ] OpenCost shows cost/month per namespace and for the whole cluster.
- [ ] Hubble shows an app's flow to Postgres.

---

## P5 — SaaS catalog (1.5 d)

**Tasks**
- `MinIO` (single node, 400 GB NFS PVC), per-app buckets and users via an idempotent `Job`.
- `CloudNativePG` operator + `Cluster` `pg` (1 instance, 15 GB) + backup to MinIO.
- `Valkey` (StatefulSet, `maxmemory 256mb`, `allkeys-lru`).
- `Strimzi` + `Kafka` (KRaft, 1 broker, 1 GB heap, 10 GB) + example `KafkaTopic`.
- `ElasticMQ` (SQS) with two example queues.
- `Mailpit` + `ntfy` + `Jasmin`/`SMPPSim` + `notify` adapter.
- `Keycloak` (realm `lab`, client `opencode`).
- Smoke-test app (`apps/demo`) consuming **every** service.

**Acceptance**
- [ ] `apps/demo` starts, writes to S3, inserts into Postgres, caches in Valkey, publishes to Kafka,
      enqueues to SQS, sends email (visible in Mailpit), push (visible in ntfy) and SMS (SMPPSim
      log) — all in one `make smoke`.
- [ ] `pg_dump`/restore of `apps/demo` documented and tested.
- [ ] A new namespace created via Git automatically receives quota/limitrange/netpol.

---

## P6 — LLM (1 d)

**Tasks**
- Jetson: JetPack 7.2.x, `gdm3` off, `nvpmodel -m 0`, `jetson_clocks` at boot.
- Role `llm_runtime`: compile `llama.cpp` with CUDA `sm_87`, install to `/opt/llama`, templated
  `llama-server.service`, models in `/opt/models` with `sha256` verification, `models.yaml` in
  `ansible/group_vars/jetson.yml`.
- Selectorless Service `llama.ai.svc` + `Endpoints` pinned to `192.168.1.20:8080`, plus a Cilium
  egress policy that only LiteLLM matches.
- `LiteLLM` (in the cluster) + Valkey cache + Langfuse + virtual keys.
- OpenCode config versioned in `docs/03-llm.md` + `make llm-key` + `make llm-verify`.

**Acceptance**
- [ ] `systemctl status llama-server` active on the Jetson and survives a reboot.
- [ ] `curl http://192.168.1.20:8080/health` OK; `tegrastats` shows GPU > 90% during inference.
- [ ] `curl https://llm.lab.internal/v1/models` lists `lab-fast`, `lab-deep`, `lab-embed`.
- [ ] OpenCode completes a real coding task using `lab/lab-fast`.
- [ ] ≥ 15 tok/s on the `fast` profile; Langfuse records tokens/latency/cost per request.
- [ ] `make llm-verify` detects drift (unit/model/hash differing from Git).
- [ ] `systemctl stop llama-server` → LiteLLM returns a clear error, fallback kicks in, alert fires.

---

## P7 — Security in `Enforce` (1 d)

**Tasks**
- Review Kyverno reports; fix legitimate violations; move to `Enforce`.
- `trivy-operator`; block policy for `CRITICAL` with a fix.
- `cosign` keyless in Forgejo Actions; `verifyImages` `Audit` → `Enforce` in `apps/*`.
- Explicit NetworkPolicy for `apps/demo`.
- k3s audit log → VictoriaLogs; alert on `exec`.

**Acceptance**
- [ ] `kubectl apply` of a privileged pod is **denied** with a clear message.
- [ ] A `:latest` image is denied.
- [ ] A pod without limits is denied.
- [ ] A pod in `apps-demo` cannot reach `data` without an explicit policy (tested and documented).

---

## P8 — Operations (1 d)

**Tasks**
- `Velero` + restic → **external** target; daily schedule; 7/4/3 retention.
- Full restore test into a clean namespace (documented with timing).
- `Forgejo` + registry + Actions (example pipeline: build → scan → sign → push → Argo).
- `make verify` (automated checklist for every phase).
- Runbooks in `07-operations.md`: OOM, node NotReady, slow Kafka, LLM OOM, secret rotation,
  k3s and JetPack upgrades, full-disk recovery.

**Acceptance**
- [ ] Restore of `apps/demo` + PVC in < 30 min, documented.
- [ ] `make verify` returns 0 and prints a readable report.
- [ ] `make destroy && make bootstrap` reproduces the lab from scratch (except flashing the Jetson).

---

## Backlog (post-v1)

| Item | Trigger |
|---|---|
| Upgrade x86 to 32 GB | As soon as budget allows — highest ROI by far |
| GPU in the x86 box (RTX 3060 12 GB) | Need for `gpt-oss-20b` or Qwen 14B |
| Cilium Gateway API instead of Traefik | Need for advanced L7/mTLS |
| OpenBao (Vault) | Dynamic database credential rotation |
| Loki/VictoriaLogs | Multi-service incident debugging |
| Knative/OpenFaaS | A real need for FaaS |
| Second cluster (staging) | When hardware exists |
| HDD → 2× HDD RAID1 or NAS | When the backup copy must survive a disk failure |

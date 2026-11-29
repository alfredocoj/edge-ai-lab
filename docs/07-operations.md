# Operations — runbooks

> Rule: every incident you fix by hand becomes a runbook here. No tribal knowledge.

## 1. Day-to-day commands

```bash
make plan                 # plan + pending decisions
make bootstrap            # P1→P3 (host, VMs, k3s, Argo CD)
make verify               # automated checklist
make smoke                # test every platform service
make llm-key NAME=app-x   # create a LiteLLM virtual key
make llm-verify           # detect drift on the Jetson runtime
make kubeconfig           # copy kubeconfig to ~/.kube/lab
make destroy              # destroy the VMs (keeps host and Jetson)
```

## 2. OOM / memory pressure {#oom}

**Symptom:** `OOMKilled` pods, `kubectl top` at the limit, high overall latency.

```bash
kubectl top pod -A --sort-by=memory | head -20
kubectl get events -A --field-selector reason=OOMKilling --sort-by=.lastTimestamp | tail
ssh srv-lab-01 'free -m; zramctl; virsh dommemstat k8s-w-01'
```

**Actions, in order:**
1. `kubectl rollout restart deploy/<suspect>` — fragmentation is sometimes the cause.
2. Reduce llama.cpp `--ctx-size` (16k → 8k frees ~1 GB on the Jetson).
3. `kubectl scale deploy/langfuse --replicas=0` (first to sacrifice).
4. Kafka: reduce `heap.opts` from 1 GB → 768 MB in the `Kafka` CR.
5. Last resort: add RAM to the host (ADR-001).

**Prevention:** every pod has limits; per-namespace quota; alert at 85% of the node.

## 3. Node `NotReady`

```bash
kubectl describe node <node> | sed -n '/Conditions/,$p'
ssh <node> 'systemctl status k3s; journalctl -u k3s -n 200 --no-pager'
ssh <node> 'df -h /var/lib; crictl ps -a | head'
```

Most common causes in the lab: disk full in `/var/lib/rancher` (images), clock skew, Cilium `init`
stuck. Recovery: `systemctl restart k3s`.

## 4. Disk full (250 GB SSD or 1 TB HDD)

**This is the most likely failure in this lab** — the SSD is small.

```bash
ssh srv-lab-01 'df -h; du -xh --max-depth=1 /var/lib/libvirt /srv 2>/dev/null | sort -h | tail'
# inside a VM
kubectl -n <ns> exec <pod> -- df -h
ssh k8s-w-01 'sudo crictl rmi --prune; sudo journalctl --vacuum-size=200M'
```

| Filling up | Fix |
|---|---|
| `/var/lib/libvirt/images` | prune old qcow2 snapshots (`virsh snapshot-delete`), remove unused ISOs |
| `/var/lib/rancher` (VM) | `crictl rmi --prune`, lower VictoriaMetrics retention |
| `/srv/nfs/k8s` (HDD) | MinIO lifecycle rules, delete old Langfuse traces, prune restic |
| logs | `journalctl --vacuum-size=500M` on host and guests |

**Guardrails:** alert at 80%, weekly `image prune` Job, thin pool monitoring
(`lvs -o data_percent`). Thin pool at 100% corrupts running VMs — never let it pass 95%.

## 5. LLM: service down / OOM on the Jetson

```bash
ssh jetson-01 'systemctl status llama-server; journalctl -u llama-server -n 200 --no-pager'
ssh jetson-01 'free -m; tegrastats --interval 1000 | head -5'
curl -s http://192.168.1.20:8080/health; curl -s http://192.168.1.20:8080/v1/models
kubectl -n ai logs deploy/litellm --tail=50   # cluster side
```

| Error | Cause | Fix |
|---|---|---|
| `CUDA out of memory` | model/context too big | lower `--ctx-size` or switch profile `deep`→`fast` |
| `failed to load model` | corrupted/incomplete GGUF | `sha256sum` against the value in `jetson.yml` |
| `Address already in use` | orphan instance | `pkill -f llama-server` then `systemctl start llama-server` |
| sudden slowdown | thermal throttling / `nvpmodel` at 15 W | `nvpmodel -m 0 && jetson_clocks` |
| 1–3 tok/s | model offloading (not enough RAM) | wrong profile; go back to 4B |
| 502 from LiteLLM | Jetson off the network / firewall | `ping` + `nc -zv 192.168.1.20 8080` |

**Profile switch:** edit `llama_models` in `ansible/group_vars/jetson.yml` and run
`ansible-playbook playbooks/jetson.yml --tags llm` (the role restarts the service with the new
model, downloads and verifies the hash). Expected downtime: 20–60 s (GGUF load from NVMe).

## 6. Kafka slow / consumer lag

```bash
kubectl -n data exec kafka-0 -- bin/kafka-consumer-groups.sh \
  --bootstrap-server localhost:9092 --describe --all-groups
```

In a single-broker lab, lag is almost always: (a) consumer with a high `max.poll.records` and
synchronous processing; (b) saturated PVC disk; (c) broker GC. Check `kubectl top pod -n data kafka-0`
and `df -h` on the PVC. For simple jobs, migrate to ElasticMQ (SQS).

## 7. Backup and restore {#backup}

| What | How | Frequency | Retention |
|---|---|---|---|
| K8s resources | Velero (daily, 02:00) | daily | 7 d / 4 w / 3 m |
| PVCs | Velero + restic | daily | same |
| Postgres | CNPG `Backup` (barman → MinIO) + weekly `pg_dump` | daily | 14 d |
| MinIO | `mc mirror` to an external target | daily | 30 d |
| Host config | `git` + `/etc` tarball | on change | — |
| age key / CA | offline (paper + password manager) | — | permanent |

**Restore (tested at P8):**

```bash
velero restore create --from-backup <backup> --include-namespaces apps-demo
kubectl -n data exec pg-1 -- pg_restore -U app -d app /backup/demo.dump
```

> **The backup target must be outside the cluster.** `/srv/backup` lives on the same 1 TB HDD as
> everything else — it protects against accidental deletion and bad deploys, **not** against disk
> failure. Keep a second copy on USB, a NAS, or B2/S3. The HDD is the fast local copy.

## 8. Secret rotation {#rotation}

```bash
# 1. generate the new value in the provider (MinIO/Postgres/Keycloak)
# 2. edit the SOPS file
sops gitops/apps/<app>/secrets.sops.yaml
# 3. commit → Argo CD syncs → ESO updates the Secret
kubectl -n <ns> get externalsecret <app> -o jsonpath='{.status.conditions}'
# 4. roll out the consumers
kubectl -n <ns> rollout restart deploy/<app>
```

Quarterly for DB/S3; immediately on suspicion. Record the date in `docs/rotation.md`.

## 9. Upgrades

### k3s (one node at a time)

```bash
ansible-playbook playbooks/k8s.yml -e k3s_version=v1.34.x+k3s1 --limit k8s-w-01
kubectl get nodes -w          # wait for Ready before the next one
ansible-playbook playbooks/k8s.yml -e k3s_version=v1.34.x+k3s1 --limit k8s-cp-01
```

The Jetson is not in the cluster and does not participate in k3s upgrades. Its lifecycle is
JetPack/llama.cpp (below).

Snapshot the `cp-01` VM **before** (it is the only control plane):

```bash
virsh snapshot-create-as k8s-cp-01 pre-upgrade-$(date +%F)
```

### Platform (Argo CD)

Change the tag in `kustomization.yaml` → PR → merge → Argo syncs. If it breaks: `git revert`.
Always one component per PR.

### JetPack

Major (6.x → 7.x) requires a **reflash**, not `apt`. Plan a window, back up models to a separate
NVMe path or re-download. Record the version in `versions.yml` and never update via `apt upgrade`.

### llama.cpp

```bash
ansible-playbook playbooks/jetson.yml --tags llm -e llama_ref=<new-commit>
```

The role builds in `/opt/llama/build`, installs to `/opt/llama/bin`, and restarts the unit.
Rollback: revert `llama_ref` in Git and re-apply. Models are independent of the binary — changing
one does not require recompiling.

## 10. Quick diagnostics

| Symptom | First command |
|---|---|
| App 502/504 | `kubectl -n apps-x logs deploy/x --tail=50` + Hubble |
| Ingress not responding | `kubectl -n platform get svc,ingress; kubectl get svc -A \| grep LoadBalancer` |
| Invalid certificate | `kubectl -n <ns> describe certificate` |
| Pod `Pending` | `kubectl describe pod` → taint/affinity/quota |
| `ImagePullBackOff` | `kubectl get events` + `crictl pull` on the node |
| Argo stuck `OutOfSync` | `argocd app diff <app>`; check CRDs/`ignoreDifferences` |
| Kyverno blocking a deploy | `kubectl get policyreport -A`; `kubectl get events --field-selector reason=PolicyViolation` |
| Can't reach the lab from outside | `tailscale status` on host and workstation |
| DHCP gave a device the wrong IP | check the reservation MAC; recreate the VM with the fixed MAC from `vms.yml` |

## 11. Cost (OpenCost)

```bash
kubectl -n observability port-forward svc/opencost 9003:9003
# UI: http://localhost:9003
```

Cost/hour is configured with the real hardware price (including power). It answers "what would this
app cost on AWS" and helps decide what to shut down. A namespace consuming 40% of the cluster
without delivering value is a candidate for `replicas: 0`.

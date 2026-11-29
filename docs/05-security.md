# Security and policy

Strategy: **nothing is trusted by default**, and the default is enforced by code (Kyverno), not by
human discipline. Mandatory progression: `Audit` → metrics → `Enforce`.

## 1. Layers

| Layer | Control |
|---|---|
| Host | Key-only SSH, `nftables` default-deny, `unattended-upgrades` (security), `auditd`, `fail2ban` |
| Node | k3s with `--protect-kernel-defaults`, default `seccomp`, `AppArmor` |
| Namespace | Pod Security Admission `restricted` (label mandatory, applied by Kyverno) |
| Pod | `runAsNonRoot`, `readOnlyRootFilesystem`, `drop: ALL`, `seccompProfile: RuntimeDefault` |
| Network | Cilium: default-deny ingress+egress per namespace, explicit allow, Hubble for auditing |
| Image | Trivy Operator (continuous scan), cosign (signature), Kyverno `verifyImages` |
| Secret | SOPS+age in Git → External Secrets → ephemeral Secret in the pod |
| API | Minimum RBAC, `ServiceAccount` per app, no `cluster-admin` outside break-glass |
| Audit | k3s `audit.log` → VictoriaLogs; alert on `exec`/`attach`/`port-forward` |

## 2. Kyverno policies (12, initial version)

| # | Policy | Type | Initial action | Final action |
|---|---|---|---|---|
| 1 | `require-standard-labels` | validate | Audit | Enforce |
| 2 | `disallow-latest-tag` | validate | Audit | Enforce |
| 3 | `require-requests-limits` | validate | Audit | Enforce |
| 4 | `disallow-privileged` (privileged, hostPID/NET/IPC, hostPath) | validate | Enforce | Enforce |
| 5 | `require-probes` (liveness+readiness on Deployments) | validate | Audit | Enforce |
| 6 | `restrict-image-registries` (allowlist) | validate | Audit | Enforce |
| 7 | `require-seccomp-runtime-default` | validate | Enforce | Enforce |
| 8 | `drop-all-capabilities` | validate | Enforce | Enforce |
| 9 | `verify-image-signatures` (cosign keyless) | verifyImages | Audit | Enforce (apps) |
| 10 | `generate-namespace-baseline` (quota + limitrange + netpol + labels) | generate | Enforce | Enforce |
| 11 | `restrict-nodeport-and-hostnetwork` | validate | Enforce | Enforce |
| 12 | `mutate-default-security-context` (runAsNonRoot, fsGroup, seccomp) | mutate | Enforce | Enforce |

Declared exceptions (never via `kubectl`) in `gitops/apps/security/kyverno/exceptions.yaml`:
`kube-system`, `cilium`, `kyverno`, `argocd` — each with a justification and a review date.

Registry allowlist: `registry.lab.internal`, `ghcr.io`, `quay.io`, `docker.io/library`,
`registry.k8s.io`, `public.ecr.aws`. Anything else is blocked.

## 3. Pod Security Admission

Every application namespace receives:

```yaml
metadata:
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

Practical consequence: an image that runs as root simply **does not start**. That is intentional —
it catches the problem in dev, not in production.

## 4. Base NetworkPolicy (generated per namespace)

```yaml
# default-deny
podSelector: {}
policyTypes: [Ingress, Egress]
---
# allow DNS
egress: [{ to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: kube-system } } }],
           ports: [{ protocol: UDP, port: 53 }, { protocol: TCP, port: 53 }] }]
---
# allow same-namespace
ingress: [{ from: [{ podSelector: {} }] }]
egress:  [{ to:   [{ podSelector: {} }] }]
---
# allow ingress from Traefik/Cilium Gateway
ingress: [{ from: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: platform } } }] }]
```

Access to `data`/`messaging`/`identity` is granted **by explicit per-app policy**, with port and
selector — not by whole namespace. Hubble shows denied traffic, which speeds up debugging.

## 5. Supply chain

```
commit → Forgejo Actions: build → trivy fs → syft SBOM → cosign sign (keyless/OIDC)
       → push registry.lab.internal/<app>@sha256:...
       → Argo CD applies by digest
       → Kyverno verifyImages (2 weeks audit → enforce)
```

- **Never** deploy by mutable tag in `apps/*`.
- `trivy-operator` produces a `VulnerabilityReport` per workload; alert on `CRITICAL` with a fix available.
- SBOM (SPDX) archived as a build artifact and in MinIO.

## 6. Secrets — full flow

```
age key (offline, 2 copies: paper + password manager)
   └─ sops encrypt → gitops/**/*.sops.yaml  (commit)
        └─ Argo CD (sops plugin) → Secret in ns `secrets`
             └─ ClusterSecretStore (kubernetes provider)
                  └─ ExternalSecret → Secret in the app namespace
                       └─ envFrom / volume (never in a ConfigMap)
```

Rotation: quarterly for DB/S3 credentials, immediately on suspicion. Runbook in
`07-operations.md#rotation`.

## 7. Human access

| Who | How | Scope |
|---|---|---|
| You (admin) | Tailscale → `kubectl` with a 12 h cert | `cluster-admin` (break-glass, audited) |
| You (day to day) | Argo CD UI / `kubectl` with `platform-admin` role | everything except `kube-system` |
| Apps/CI | ServiceAccount + projected token | own namespace |
| LLM/apps | LiteLLM virtual key | allowed models + budget |

No root password login, no anonymous `kubectl`, no dashboard exposed without auth. The k3s API
listens on the internal network and the tailnet only (never on ingress).

**Jetson (outside the cluster).** Only two LAN ports open: `22` (SSH, key-only, from `srv-lab-01`
and the workstation) and `8080` (llama-server, **no** authentication of its own). `8080` is allowed
by `nftables` **only** for the `k8s-w-01` IP — LiteLLM is the only client, and it is the component
that applies auth, rate limit, and budget. Never expose `8080` on the router.

**Tailscale ACLs.** Default deny; one group (`lab-admins`) allowed to reach `srv-lab-01:22`,
`srv-lab-01:6443`, `srv-lab-01:443`, and `jetson-01:22`. `jetson-01:8080` is explicitly **not**
granted to user devices — only to the worker's node identity, keeping the "single client" rule
enforced at two layers.

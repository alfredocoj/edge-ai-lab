# CLAUDE.md

Homelab infrastructure repo (`edge-ai-lab`): a KVM hypervisor running a 3-node k3s cluster (x86) plus a Jetson Orin Nano serving a local LLM. There is no application code. The repo holds Ansible, GitOps manifests, shell scripts and docs.

## Two sources of truth

- `ansible/` covers host-level work: OS, KVM/VMs, k3s, Cilium, Argo CD bootstrap, and the Jetson runtime.
- `gitops/` covers cluster-level manifests. **It is superseded.** Argo CD now reads from the external `argocd-umbrella-chart` repo (`charts/lab-root`), so `gitops/` is no longer applied. Service enable/disable happens in that repo's `values.yaml`. Check before editing `gitops/`.
- Never `kubectl apply` by hand. The cluster is reconciled by Argo CD.

## Layout

- `ansible/inventory/` has hosts `srv-lab-01` (.50), `k8s-cp-01` (.51), `k8s-w-01` (.52), `k8s-w-02` (.53) and `jetson-01` (.70). `group_vars/all/` holds network, versions (pinned) and VM definitions.
- `ansible/playbooks/` has `init_user` (P0), `site` (P1 host), `vm_provision` (P2), `k8s` (P3), `bootstrap` (site, vms and k8s in one run), `jetson` (P6) and `destroy`.
- `ansible/roles/` has host roles (`base hardening kvm_host nfs_server dns tailscale`), `vm_provision` (cloud-init plus virt-install), cluster roles (`k3s_server k3s_agent cilium gitops_bootstrap`) and Jetson roles (`jetson_base llm_runtime`).
- `scripts/` has `verify.sh` (read-only acceptance checks), `smoke.sh` (in-cluster service tests) and `llm-key.sh` (LiteLLM virtual keys).
- `docs/00..07-*.md` cover plan, ADRs, architecture, LLM, platform, security, roadmap and runbooks. `docs/inventory.md` is the P0 hardware worksheet.

## Commands

Run everything via `make` from a Linux/WSL/macOS shell. Native Windows is not supported, because the Makefile uses bash, `~/.ssh/id_ed25519` and `$HOME`. `make help` lists the targets.

- `make deps` installs Ansible collections.
- `make lint` runs yamllint (`.yamllint`) and ansible-lint, and skips whichever isn't installed.
- `make check` syntax-checks the playbooks.
- `make init-user`, `host`, `vms`, `k8s`, `bootstrap` and `llm` provision things, in that order.
- `make destroy` removes the VMs only.
- `make kubeconfig` writes `~/.kube/lab`. `make verify` and `make smoke` run the checks.
- `make vm-list`, `vm-start`, `vm-stop` and `vm-console` take `NAME=...`.
- `make llm-key NAME=app-x` creates a LiteLLM key. `make llm-verify` detects drift on the Jetson.
- `make argocd-password` and `make headlamp-token [ROLE=admin]` print credentials.

Pass extra vars with `cd ansible && ansible-playbook playbooks/k8s.yml -e gitops_revision=<branch>`. The Makefile exports `ANSIBLE_CONFIG`, so set it yourself if you call ansible directly outside it.

## Conventions

- YAML lint: line length max 200, `truthy` allows only `true`/`false`, no document-start marker, and `*.j2` files are ignored.
- IPs, sizes and versions live in `group_vars`. Don't hardcode them in roles. The Makefile hardcodes IPs for its ssh helpers, so keep it in sync with the inventory.
- LoadBalancer pool is `.60`-`.65` (`.60` is the ingress, `*.lab.internal`), and `.51`-`.65` must stay outside router DHCP.
- Playbooks run against real hardware over SSH as the `lab` user. Treat `host`, `vms` and `destroy` as potentially disruptive. The bridge switch on `.50` can drop SSH, so console access is needed.
- Kyverno policies are `Audit` for app namespaces and `Enforce` for critical ones.

## Known limits

- VM disks are qcow2 files in `/home/libvirt/images` (`lab_vm_images_dir`), not an LVM thin pool. `/var` is only ~6 GB, so never put images there. A full filesystem pauses every VM ("No space left on device"). Keep `/home` under 90%.
- The 1 TB HDD is a single disk holding MinIO data and the local backups.
- `local-path` PVCs die with `k8s-w-01`.

SHELL := /bin/bash
.DEFAULT_GOAL := help

ANSIBLE_DIR := ansible
PLAYBOOKS   := $(ANSIBLE_DIR)/playbooks
KUBECONFIG_LAB := $(HOME)/.kube/lab
SECRETS     := $(HOME)/.lab-secrets.yml
HOST        := lab@192.168.1.50
CP          := lab@192.168.1.51
SSH         := ssh -i $(HOME)/.ssh/id_ed25519
export ANSIBLE_CONFIG := $(CURDIR)/$(ANSIBLE_DIR)/ansible.cfg

.PHONY: help plan deps lint check host vms k8s bootstrap llm destroy kubeconfig \
        verify smoke llm-key llm-verify argocd-password headlamp-token \
        init-user vm-list vm-start vm-stop vm-console

help: ## Show available targets
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

plan: ## Show the topology and the order of the first run
	@echo "LAB: KVM + k3s + Argo CD"
	@echo
	@echo "  srv-lab-01  192.168.1.50   hypervisor (4 cores, 16 GB)"
	@echo "  k8s-cp-01   192.168.1.51   2 vCPU, 4 GB"
	@echo "  k8s-w-01    192.168.1.52   2 vCPU, 4.5 GB"
	@echo "  k8s-w-02    192.168.1.53   2 vCPU, 4.5 GB"
	@echo "  LB pool     192.168.1.60-65  (.60 = ingress), gateway .254"
	@echo
	@echo "First run:"
	@echo "  1. keep .51-.65 out of the router's DHCP pool"
	@echo "  2. have console access to .50 (the bridge switch can drop SSH)"
	@echo "  3. push the umbrella repo branch (Argo CD reads from GitHub)"
	@echo "  4. make deps && make init-user && make bootstrap"
	@echo "  5. make kubeconfig && make verify"

init-user: ## P0 — create the 'lab' account (run once, asks for your sudo password)
	cd $(ANSIBLE_DIR) && ansible-playbook playbooks/init_user.yml -e ansible_user=alfredo -K

deps: ## Install the Ansible collections
	cd $(ANSIBLE_DIR) && ansible-galaxy collection install -r requirements.yml

lint: ## Lint YAML and playbooks
	@command -v yamllint >/dev/null && yamllint -c .yamllint gitops ansible || echo "yamllint not installed, skipping"
	@command -v ansible-lint >/dev/null && (cd $(ANSIBLE_DIR) && ansible-lint) || echo "ansible-lint not installed, skipping"

check: ## Syntax-check every playbook and dry-run against the hosts
	cd $(ANSIBLE_DIR) && ansible-playbook playbooks/site.yml --syntax-check
	cd $(ANSIBLE_DIR) && ansible-playbook playbooks/vm_provision.yml --syntax-check
	cd $(ANSIBLE_DIR) && ansible-playbook playbooks/k8s.yml --syntax-check
	cd $(ANSIBLE_DIR) && ansible-playbook playbooks/jetson.yml --syntax-check

host: ## P1 — provision the hypervisor (Debian, KVM, NFS, DNS, Tailscale)
	cd $(ANSIBLE_DIR) && ansible-playbook playbooks/site.yml

vms: ## P2a — create or reconcile the VMs
	cd $(ANSIBLE_DIR) && ansible-playbook playbooks/vm_provision.yml

k8s: ## P2b/P3 — k3s, Cilium, Argo CD and the root application
	cd $(ANSIBLE_DIR) && ansible-playbook playbooks/k8s.yml

bootstrap: ## P1-P3 — the whole x86 side in one run
	cd $(ANSIBLE_DIR) && ansible-playbook playbooks/bootstrap.yml

llm: ## P6 — provision the Jetson (llama.cpp build, model, service)
	cd $(ANSIBLE_DIR) && ansible-playbook playbooks/jetson.yml

destroy: ## Destroy the VMs (keeps the host and the Jetson)
	cd $(ANSIBLE_DIR) && ansible-playbook playbooks/destroy.yml

kubeconfig: ## Copy the cluster kubeconfig to ~/.kube/lab
	@mkdir -p $(HOME)/.kube
	@$(SSH) $(CP) "sudo cat /etc/rancher/k3s/k3s.yaml" \
	  | sed 's|127.0.0.1|192.168.1.51|' > $(KUBECONFIG_LAB)
	@chmod 600 $(KUBECONFIG_LAB)
	@echo "Wrote $(KUBECONFIG_LAB) (export KUBECONFIG=$(KUBECONFIG_LAB))"

argocd-password: ## Print the Argo CD admin password
	@KUBECONFIG=$(KUBECONFIG_LAB) kubectl -n argo-cd get secret argocd-initial-admin-secret \
	  -o jsonpath='{.data.password}' | base64 -d; echo

headlamp-token: ## Print a Headlamp login token (ROLE=viewer|admin)
	@KUBECONFIG=$(KUBECONFIG_LAB) kubectl -n headlamp create token headlamp-$(or $(ROLE),viewer) --duration=8h

vm-list: ## List the VMs on the hypervisor
	@$(SSH) $(HOST) "sudo virsh list --all"

vm-start: ## Start a VM: make vm-start NAME=k8s-w-01
	@test -n "$(NAME)" || { echo "usage: make vm-start NAME=k8s-w-01" >&2; exit 1; }
	@$(SSH) $(HOST) "sudo virsh start $(NAME)"

vm-stop: ## Gracefully shut a VM down: make vm-stop NAME=k8s-w-01
	@test -n "$(NAME)" || { echo "usage: make vm-stop NAME=k8s-w-01" >&2; exit 1; }
	@$(SSH) $(HOST) "sudo virsh shutdown $(NAME)"

vm-console: ## Serial console of a VM (exit with Ctrl+]): make vm-console NAME=k8s-cp-01
	@test -n "$(NAME)" || { echo "usage: make vm-console NAME=k8s-cp-01" >&2; exit 1; }
	@$(SSH) -t $(HOST) "sudo virsh console $(NAME)"

verify: ## Run the automated acceptance checklist
	bash scripts/verify.sh

smoke: ## Test every platform service from inside the cluster
	bash scripts/smoke.sh

llm-key: ## Create a LiteLLM virtual key: make llm-key NAME=app-x
	@test -n "$(NAME)" || { echo "usage: make llm-key NAME=app-x" >&2; exit 1; }
	bash scripts/llm-key.sh "$(NAME)"

llm-verify: ## Detect drift between the Jetson LLM runtime and Git
	cd $(ANSIBLE_DIR) && ansible-playbook playbooks/jetson.yml --check --diff --tags llm
	@curl -fsS http://192.168.1.70:8080/health && echo && echo "llama-server: healthy"

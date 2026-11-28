REGISTRY ?= docker.io
IMAGE    ?= contador

# VCS_REF e VERSION: calculados uma única vez, e só se algum alvo usar (lint não precisa do cog).
# "X = $(eval X := ...)$(X)": na primeira leitura troca a si mesma pelo valor e não roda de novo.
# Valor passado na linha de comando (o CI passa VERSION pronta) tem prioridade; variável de ambiente não.
# "1.5.0" numa tag v1.5.0; "1.5.0-rc.3.gd743945" fora de tag (ver scripts/versao.sh).
ifneq ($(origin VCS_REF),command line)
VCS_REF = $(eval VCS_REF := $$(shell git rev-parse HEAD))$(VCS_REF)
endif
ifneq ($(origin VERSION),command line)
VERSION = $(eval VERSION := $$(shell ./scripts/versao.sh))$(VERSION)
endif

.PHONY: image image-push image-test image-scan lint deploy release \
        ansible-deps ansible-lint ansible-molecule ansible-canary ansible-verify ansible-rollout ansible-platform ansible-idempotency lab-from-scratch

image:  ## builda a imagem com tag rastreável até o commit
	@test -n "$(VERSION)" || { echo "erro: VERSION vazia (scripts/versao.sh falhou; cog instalado?)" >&2; exit 1; }
	docker build \
	  --build-arg REGISTRY=$(REGISTRY) \
	  --build-arg VCS_REF=$(VCS_REF) \
	  --build-arg VERSION=$(VERSION) \
	  -t $(IMAGE):$(VERSION) .
	@echo "imagem: $(IMAGE):$(VERSION)"

image-push:  ## publica no registry; nunca sobrescreve tag (mesmo commit = nada a fazer)
	./scripts/publicar-imagem.sh "$(IMAGE)" "$(VERSION)" "$(VCS_REF)" "$(REGISTRY)"

image-test: image  ## verificações da Parte 1
	./scripts/test-image.sh $(IMAGE):$(VERSION)

TRIVY_IMAGE ?= aquasec/trivy:0.58.1

image-scan: image  ## CVEs HIGH/CRITICAL com correção (trivy em contêiner, sem instalar nada)
	docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v trivy-cache:/root/.cache \
	  $(TRIVY_IMAGE) image --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 $(IMAGE):$(VERSION)

lint:  ## hadolint no Dockerfile e shellcheck nos scripts
	docker run --rm -i hadolint/hadolint:v2.12.0 < Dockerfile
	shellcheck -x docker/entrypoint.sh scripts/*.sh
	cd bootstrap && shellcheck -x bootstrap.sh

deploy:  ## contrato com o pipeline: make deploy AMBIENTE=homologacao IMAGE_TAG=<tag> (IMAGE e KUBE_CONTEXT no ambiente)
	./scripts/deploy.sh $(AMBIENTE) $(IMAGE_TAG)

release:  ## cria e envia a tag vX.Y.Z calculada pelo cog (só da develop, com confirmação)
	./scripts/release.sh

# ---------------------------------------------------------------- Parte 4: Ansible (ansible/)
# Fluxo com dezenas de nós: ansible-canary → ansible-verify → ansible-rollout.
# Servidor recém-entregue ou já preparado, tanto faz: cada host detecta com quem conectar (deployer ou
# usuário de entrega) e fica pronto numa passada só. Frota mista funciona.
ANSIBLE_PLAYBOOK = cd ansible && uv run ansible-playbook
LIMIT ?= canary

ansible-deps:  ## install Ansible, linters and collections at locked versions (uv.lock)
	cd ansible && uv sync --group dev && uv run ansible-galaxy collection install -r requirements.yml

ansible-lint:  ## syntax-check + ansible-lint (production profile) + yamllint (Part 4 and the lab egress VM)
	$(ANSIBLE_PLAYBOOK) --syntax-check playbooks/*.yml
	cd ansible && uv run ansible-lint && uv run yamllint . ../bootstrap/egress
	cd ansible && ANSIBLE_ROLES_PATH=../bootstrap/egress/roles uv run ansible-playbook -i localhost, --syntax-check ../bootstrap/egress/egress.yml

ansible-molecule:  ## test the roles that could lock someone out (container, no VM)
	cd ansible/roles/deploy_user && uv run molecule test
	cd ansible/roles/ssh_hardening && uv run molecule test

ansible-canary:  ## step 1: controller(s) + the canary node
	$(ANSIBLE_PLAYBOOK) playbooks/prepare_nodes.yml --limit 'controllers,canary'

ansible-verify:  ## read-only checks (LIMIT=canary by default; LIMIT=cluster for all nodes)
	$(ANSIBLE_PLAYBOOK) playbooks/verify.yml --limit '$(LIMIT)'

ansible-rollout:  ## after the canary is verified: remaining workers, in self-verifying batches
	$(ANSIBLE_PLAYBOOK) playbooks/prepare_nodes.yml --limit 'workers:!canary'

ansible-platform:  ## issuers, secret store, local-path and app namespace with quota (charts: k0s.yaml)
	$(ANSIBLE_PLAYBOOK) playbooks/platform.yml

# bash + pipefail só neste alvo: sem isso o código de saída seria o do awk, e um playbook que falha
# (failed/unreachable, ou parado antes do recap) passaria como "idempotente".
ansible-idempotency: SHELL := /bin/bash
ansible-idempotency: .SHELLFLAGS := -o pipefail -c
ansible-idempotency:  ## run everything again; FAIL if the playbook fails or any task changes something
	@$(ANSIBLE_PLAYBOOK) playbooks/site.yml \
	  | awk '{ print } \
	         / changed=/ { recap = 1; for (i = 1; i <= NF; i++) { split($$i, kv, "="); \
	           if ((kv[1] == "changed" || kv[1] == "failed" || kv[1] == "unreachable") && kv[2] > 0) bad = 1 } } \
	         END { if (!recap) { print "ERROR: the playbook never reached PLAY RECAP"; exit 1 } \
	               if (bad) { print "ERROR: changed, failed or unreachable > 0 above"; exit 1 } \
	               print "idempotent: changed=0, failed=0, unreachable=0 on every host" }'

# Prova do zero, sem intervenção: lab novo (VMs + VM de saída) → canário → verificação → resto → plataforma
# → idempotência. As chaves (bootstrap/.ssh) e a CA do lab (bootstrap/.pki) são mantidas, como as da organização.
lab-from-scratch:  ## DESTROY the lab VMs and rebuild everything from scratch (~12 min)
	$(MAKE) -C bootstrap destroy
	$(MAKE) -C bootstrap up
	$(MAKE) ansible-canary
	$(MAKE) ansible-verify
	$(MAKE) ansible-rollout
	$(MAKE) ansible-platform
	$(MAKE) ansible-verify LIMIT=cluster
	$(MAKE) ansible-idempotency

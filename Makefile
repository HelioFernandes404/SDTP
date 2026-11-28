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
        ansible-deps ansible-lint ansible-molecule ansible-saida ansible-canario ansible-verificar ansible-resto ansible-plataforma ansible-idempotencia lab-do-zero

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
# Fluxo com dezenas de nós: ansible-canario → ansible-verificar → ansible-resto.
# Servidor recém-entregue ou já preparado, tanto faz: cada host detecta com quem conectar (deployer ou
# usuário de entrega) e fica pronto numa passada só. Frota mista funciona.
ANSIBLE_PLAYBOOK = cd ansible && uv run ansible-playbook
LIMITE ?= canario

ansible-deps:  ## Ansible e linters com versão travada (uv.lock) + coleções
	cd ansible && uv sync --group dev && uv run ansible-galaxy collection install -r requirements.yml

ansible-lint:  ## syntax-check + ansible-lint (profile production) + yamllint
	$(ANSIBLE_PLAYBOOK) --syntax-check playbooks/*.yml
	cd ansible && uv run ansible-lint && uv run yamllint .

ansible-molecule:  ## testa as roles que podem trancar alguém fora (contêiner, sem VM)
	cd ansible/roles/usuario_deployer && uv run molecule test
	cd ansible/roles/ssh && uv run molecule test

ansible-saida:  ## VM de saída da rede restrita (squid + Harbor); antes dos nós
	$(ANSIBLE_PLAYBOOK) playbooks/saida.yml

ansible-canario:  ## 1º passo: controller(s) + o nó canário
	$(ANSIBLE_PLAYBOOK) playbooks/preparar_no.yml --limit 'controllers,canario'

ansible-verificar:  ## checagem só leitura (LIMITE=canario por padrão; LIMITE=cluster para todos)
	$(ANSIBLE_PLAYBOOK) playbooks/verificar.yml --limit '$(LIMITE)'

ansible-resto:  ## depois do canário verificado: os demais workers (controllers já foram no canário), em lotes
	$(ANSIBLE_PLAYBOOK) playbooks/preparar_no.yml --limit 'workers:!canario'

ansible-plataforma:  ## issuers, cofre, local-path e namespace do app com quota (charts: k0s.yaml)
	$(ANSIBLE_PLAYBOOK) playbooks/plataforma.yml

# bash + pipefail só neste alvo: sem isso o código de saída seria o do awk, e um playbook que falha
# (failed/unreachable, ou parado antes do recap) passaria como "idempotente".
ansible-idempotencia: SHELL := /bin/bash
ansible-idempotencia: .SHELLFLAGS := -o pipefail -c
ansible-idempotencia:  ## roda tudo de novo e FALHA se o playbook falhar ou se alguma task mudar algo
	@$(ANSIBLE_PLAYBOOK) playbooks/site.yml \
	  | awk '{ print } \
	         / changed=/ { recap = 1; for (i = 1; i <= NF; i++) { split($$i, kv, "="); \
	           if ((kv[1] == "changed" || kv[1] == "failed" || kv[1] == "unreachable") && kv[2] > 0) ruim = 1 } } \
	         END { if (!recap) { print "ERRO: o playbook não chegou ao PLAY RECAP"; exit 1 } \
	               if (ruim) { print "ERRO: changed, failed ou unreachable > 0 acima"; exit 1 } \
	               print "idempotente: changed=0, failed=0, unreachable=0 em todos os hosts" }'

# Prova do zero, sem intervenção: VMs novas → saída → canário → verificação → resto → plataforma → idempotência.
# As chaves (bootstrap/.ssh) e a CA do lab (bootstrap/.pki) são mantidas, como as da organização.
lab-do-zero:  ## APAGA as VMs do lab e refaz tudo do zero (~30 min)
	$(MAKE) -C bootstrap destroy
	$(MAKE) -C bootstrap up
	$(MAKE) ansible-saida
	$(MAKE) ansible-canario
	$(MAKE) ansible-verificar
	$(MAKE) ansible-resto
	$(MAKE) ansible-plataforma
	$(MAKE) ansible-verificar LIMITE=cluster
	$(MAKE) ansible-idempotencia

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
# Primeiro acesso a servidor recém-entregue (ainda sem o deployer): USUARIO=bootstrap.
ANSIBLE_PLAYBOOK = cd ansible && uv run ansible-playbook
ifeq ($(USUARIO),bootstrap)
ANSIBLE_ACESSO = -e acesso_usuario=bootstrap -e acesso_chave=id_ed25519
endif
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
	$(ANSIBLE_PLAYBOOK) playbooks/saida.yml $(ANSIBLE_ACESSO)

ansible-canario:  ## 1º passo: controller(s) + o nó canário
	$(ANSIBLE_PLAYBOOK) playbooks/preparar_no.yml --limit 'controllers,canario' $(ANSIBLE_ACESSO)

ansible-verificar:  ## checagem só leitura (LIMITE=canario por padrão; LIMITE=cluster para todos)
	$(ANSIBLE_PLAYBOOK) playbooks/verificar.yml --limit '$(LIMITE)'

ansible-resto:  ## depois do canário verificado: os demais workers (controllers já foram no canário), em lotes
	$(ANSIBLE_PLAYBOOK) playbooks/preparar_no.yml --limit 'workers:!canario' $(ANSIBLE_ACESSO)

ansible-plataforma:  ## issuers, cofre, local-path e namespace do app com quota (charts: k0s.yaml)
	$(ANSIBLE_PLAYBOOK) playbooks/plataforma.yml

ansible-idempotencia:  ## roda tudo de novo e FALHA se alguma task mudar algo (changed > 0)
	@$(ANSIBLE_PLAYBOOK) playbooks/site.yml | tee /dev/stderr \
	  | awk '/ changed=/ { split($$0, a, "changed="); split(a[2], b, " "); if (b[1] > 0) mudou = 1 } \
	         END { if (mudou) { print "ERRO: não idempotente (changed > 0 acima)"; exit 1 } else print "idempotente: changed=0 em todos os hosts" }'

# Prova do zero, sem intervenção: VMs novas → saída → canário → verificação → resto → plataforma → idempotência.
# Cada servidor novo é preparado em duas passadas: a 1ª como o usuário de entrega (bootstrap), a 2ª como
# deployer (remove o bootstrap). As chaves (bootstrap/.ssh) e a CA do lab (bootstrap/.pki) são mantidas.
lab-do-zero:  ## APAGA as VMs do lab e refaz tudo do zero (~30 min)
	$(MAKE) -C bootstrap destroy
	$(MAKE) -C bootstrap up
	$(MAKE) ansible-saida USUARIO=bootstrap
	$(MAKE) ansible-saida
	$(MAKE) ansible-canario USUARIO=bootstrap
	$(MAKE) ansible-canario
	$(MAKE) ansible-verificar
	$(MAKE) ansible-resto USUARIO=bootstrap
	$(MAKE) ansible-resto
	$(MAKE) ansible-plataforma
	$(MAKE) ansible-verificar LIMITE=cluster
	$(MAKE) ansible-idempotencia

# Contador: migração de Docker Swarm para k0s

O contador da [stack original](docker-stack.yml) roda em duas réplicas no k0s. No [teste do lab](docs/evidencias/parte3-verify.txt), os dois workers responderam por HTTPS em `contador.exemplo.local`, com o certificado validado pela CA. Os dois **pods**, porém, ficaram no mesmo worker: compartilham um volume local. O serviço tolerou a troca de pods; perder o nó do volume ainda o tira do ar.

O lab usa quatro VMs Ubuntu 24.04: um controller, dois workers e uma VM de saída com Squid e Harbor. O deploy foi testado nesse cluster. No GitHub, o build publica a imagem e o deploy é simulado. [Enunciado completo](ENUNCIADO.md).

## Parte 1 — Imagem

O [Dockerfile](Dockerfile) fixa a base Python por digest e roda com UID/GID `10001:10001`. O [entrypoint](docker/entrypoint.sh) lê `/run/secrets/api_token` na inicialização e encerra com erro se o arquivo estiver ausente ou vazio. O build não recebe `API_TOKEN`.

Na raiz de um clone com histórico e tags, com Docker, Make, Bash, curl, zstd e Cocogitto 7 (`cog`) no `PATH`:

```sh
make image-test                        # constrói a imagem, sobe o contador e testa com token descartável
make image REGISTRY=mirror.gcr.io      # mesmo build usando o mirror para a base
```

O [teste](scripts/test-image.sh) confere o UID em execução, o `401`/`200` de `POST /reset`, a ausência do token de teste nas camadas e a saída limpa em menos de 2 s. Para esta última, alterei o [app](app/app.py) para tratar `SIGTERM`: antes, `docker stop` esperava 10 s e terminava com `SIGKILL`.

## Parte 2 — Pipeline

No [GitLab CI](.gitlab-ci.yml), o build publica no registry do projeto e passa a tag aos jobs de deploy. A label OCI `org.opencontainers.image.revision` guarda o SHA completo.

| Evento | Imagem publicada (exemplo) | Deploy |
|---|---|---|
| Push na `develop` | `1.5.0-rc.3.gd743945` | Homologação automática, se o commit ainda for a ponta da branch |
| Tag `v1.5.0` | `1.5.0` | Produção, ao aprovar o job manual |

```sh
scripts/versao.sh                     # mostra a tag que o build local usaria
# Com gitlab-ci-local, liste os jobs sem publicar nem implantar:
gitlab-ci-local --list --variable CI_PIPELINE_SOURCE=push --variable CI_COMMIT_BRANCH=develop
gitlab-ci-local --list --variable CI_COMMIT_TAG=v1.5.0 --variable CI_COMMIT_BRANCH=
```

Para lançar uma versão, `make release` na `develop` sincronizada calcula a próxima versão pelos Conventional Commits e pede confirmação antes de criar e enviar a tag. No GitLab, configure `KUBECONFIG` (variável *File*) e `KUBE_CONTEXT` por ambiente, proteja `develop` e as tags `v*` e use um runner com acesso ao cluster. O build usa Docker-in-Docker; `BASE_REGISTRY` seleciona o mirror.

O [GitHub Actions](.github/workflows/pipeline.yml) publica no GHCR. Como o runner não alcança o lab, `DEPLOY_SIMULADO=true` registra o comando de deploy sem executá-lo. Sem essa opção, faltar a configuração de acesso faz o job falhar.

## Parte 3 — Kubernetes

Escolhi um [chart Helm comum](charts/service/) para não copiar manifests a cada migração. As diferenças do contador ficam nos [values do serviço e de cada ambiente](services/contador/). O [deploy](scripts/deploy.sh) combina esses arquivos com a tag publicada pelo pipeline.

| Comportamento no Swarm | Como ficou no Kubernetes |
|---|---|
| Imagem e variáveis | `image.repository` e `image.tag` vêm do build; `DATA_DIR=/data` e `APP_MESSAGE` ficam nos values. |
| Rede `traefik-public`, host e TLS na porta 8080 do serviço | Ingress Traefik em `https://contador.exemplo.local`, certificado emitido pelo cert-manager e Service ClusterIP na porta 8080. A NetworkPolicy só admite tráfego dos pods do Traefik. |
| Segredo externo montado como `api_token` | External Secrets sincroniza o cofre com um Secret montado no mesmo caminho. Como o app lê o token uma vez, o Reloader reinicia os pods quando o Secret muda. |
| Volume local em `/data` | No Swarm, réplicas em nós diferentes podem manter contagens diferentes. Um único PVC `local-path` (ReadWriteOnce) preserva uma contagem e prende as duas réplicas ao nó do volume. |
| Healthcheck `/health` | Esse caminho retorna 404. Startup e readiness usam `/healthz`, que verifica a permissão de escrita em `/data`. A liveness testa a porta TCP para não reiniciar o processo por falha de armazenamento. |
| Duas réplicas, atualização de uma por vez, `start-first` e rollback | Deployment com `maxSurge: 1`, `maxUnavailable: 0` e `preStop` de 5 s para o Traefik parar de encaminhar ao pod antigo. Se o upgrade falhar, o Helm restaura a revisão anterior e o job falha. |
| Limites de 0,50 CPU e 128M | Mantidos (`500m`, `128M`); requests de `50m` e `64M` para o agendamento. |

Compartilhar o arquivo revelou uma corrida: o `threading.Lock` só protegia um processo. Em 400 requisições, [houve 20 respostas 502 e 61 incrementos perdidos](docs/evidencias/parte3-concorrencia-antes.txt). Acrescentei `flock` entre processos e um temporário por gravação. [Repetindo o teste](docs/evidencias/parte3-verify-rollout.txt), as 400 responderam 200, sem perder visitas. No mesmo log, o deploy de uma tag inexistente falhou e o Helm fez rollback; as 526 requisições durante o teste não tiveram erro.

```sh
mise install                           # versões de Helm, kubectl, kubeconform e yq do mise.toml
make chart-lint                        # valida todos os serviços e ambientes sem cluster

# Com o lab preparado pela Parte 4 e jq instalado:
make lab-kubeconfig
make lab-deploy IMAGE_TAG=1.4.3-rc.86.g90e64ad
make verify                            # verifica HTTPS, réplicas e token; os GETs incrementam o contador
make verify-rollout                    # só no lab: gira o token, zera o contador e força um rollback
```

## Parte 4 — Ansible

O [playbook](ansible/playbooks/prepare_nodes.yml) cria `deployer` com chave SSH e sudo. Antes de bloquear senha e root, abre uma **nova conexão** e testa `sudo -n` com a chave. Em seguida prepara módulos do kernel, sysctl e swap e instala o k0s por binário com checksum fixo. O containerd vem com o k0s.

Com `uv` e os [requisitos de KVM/libvirt](bootstrap/README.md#requisitos) no host:

```sh
make ansible-deps
make -C bootstrap up
make ansible-canary                    # no lab novo: prepara o controller e um único worker
make ansible-verify                    # confira SSH efetivo, k0s e nó Ready antes de prosseguir
```

Só após aprovar o canário:

```sh
make ansible-rollout                   # demais workers: lotes de 1, 5 e depois 20%; falha interrompe
make ansible-platform                  # prepara o namespace, o cofre e o armazenamento da Parte 3
make ansible-idempotency               # reaplica; exige changed=0, failed=0 e unreachable=0
```

Testado nas VMs: [segunda aplicação sem mudanças](docs/evidencias/parte4-lab-from-scratch.txt) e configuração efetiva do SSH [antes](docs/evidencias/parte4-sshd-antes.txt) e [depois](docs/evidencias/parte4-sshd-depois.txt). Para repetir a execução completa das Partes 3 e 4, `make lab-from-scratch IMAGE_TAG=1.4.3-rc.86.g90e64ad` **apaga as VMs do lab** e as recria.

## Riscos e o que ficou de fora

- **Estado em disco:** antes de migrar cada serviço, verificaria se há dados divergentes nos nós do Swarm e qual cópia preservar. Para o contador sobreviver à perda de um worker, testaria armazenamento replicado RWX (incluindo `flock` entre nós) ou moveria o estado para um banco.
- **Rede restrita:** um mirror sem a imagem ou um domínio ausente na allowlist pode travar vários deploys. O lab [registrou o bloqueio no proxy](bootstrap/README.md#o-que-o-lab-pegou). Validaria imagens, charts e redirecionamentos na rede de homologação antes de cada lote.
- **Chart compartilhado:** um erro no template pode afetar vários serviços. O CI valida todos os values; em produção, atualizaria a versão do chart por serviço, começando pelo canário.
- **Promoção:** o pipeline da tag reconstrói a imagem. Com mais tempo, promoveria o digest que passou em homologação. O [exemplo de Argo CD](argocd/) não foi aplicado; hoje quem implanta é o Helm chamado pelo pipeline.
- **Limites do lab:** há um único controller e o OpenBao roda em modo dev. Em produção, usaria controllers com quórum e um cofre persistente com autenticação Kubernetes. O chart continuaria recebendo apenas o nome da chave.

## Uso de IA

Usei Claude Code (Opus) para escrever e testar a imagem, os pipelines, o chart, as roles e o lab. O Codex revisou os planos. Na imagem, rejeitei a sugestão de subir sem token. No Ansible, mantive o teste de login por uma segunda conexão antes de endurecer o SSH. Na migração, minha primeira ideia era trocar o storage por Longhorn; o teste mostrou por que ainda era preciso corrigir a concorrência no app. Usei OpenCode para condensar este README e conferir os comandos contra o repositório.

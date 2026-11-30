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

### Decisões da Parte 3

- **Chart genérico em vez de um chart do contador ou de Kustomize.** Com centenas de serviços, o template é escrito uma vez e cada serviço é uma pasta de values. O Helm também traz histórico e rollback. O custo é que um erro no template atinge todos (ver Riscos).
- **Uma pasta por ambiente e `enabled` obrigatório.** Os defaults do chart já são seguros: não-root, rootfs só leitura, probes, resources e nenhum token da API no pod. `ingress`, `persistence`, `externalSecret` e `networkPolicy` não têm valor padrão, e o schema obriga cada serviço a declarar. Lendo só o values dá para saber tudo o que o serviço usa.
- **Regras específicas sem fork do chart.** Um serviço que precisa de algo a mais usa `command`/`args`, `initContainers`, `sidecars`, `extraVolumes` ou `extraObjects`. Sidecars e initContainers herdam o securityContext padrão. `extraObjects` aceita só alguns tipos, nunca Secret, e só no namespace da release. Quando três ou mais serviços precisam da mesma coisa, ela vira chave oficial do chart. Um [serviço fictício](charts/service/ci/escape-values.yaml) exercita todas essas opções no CI.
- **Versão própria do chart.** O chart serve todos os serviços, então não acompanha a versão do app. Ele usa a tag `chart-vX.Y.Z` (`make chart-release`), e o CI falha se o chart mudar sem subir a versão. Assim, atualizar o chart vira canário: um cluster e um serviço de cada vez.
- **External Secrets + Reloader**, em vez de Secret criado no pipeline ou Sealed Secrets. Girar o token no cofre reinicia os pods sem passo manual, e o chart só conhece o nome da chave. Uso o Reloader em `reloadStrategy: annotations`: no modo padrão ele grava uma variável no contêiner, que um Argo CD com `selfHeal` desfaria a cada rotação.
- **`--rollback-on-failure` em vez de só falhar o job.** Sem ele, o cluster ficaria na revisão quebrada. O contrato `make deploy AMBIENTE= IMAGE_TAG=` da Parte 2 não mudou: só o corpo do `scripts/deploy.sh`.
- **Privilégio mínimo no deploy.** Namespace, ResourceQuota, LimitRange e RBAC ficam com a plataforma (Ansible). O deploy usa um kubeconfig com Role só no namespace `contador`, o mesmo privilégio que o CI teria; o admin fica só para o `verify-rollout`. Se o chart tentar criar algo fora do namespace, o deploy falha no lab.
- **Camada por cluster.** [`clusters/<id>.yaml`](clusters/) diz o que roda em cada cluster e com qual versão do chart. O id segue `<org>-<ambiente>-<regional>-<seq>`. Os mesmos identificadores iriam como labels externos nas métricas, para os alertas agruparem por cluster e regional. Hoje o `make deploy` não lê esses arquivos; o CI só os valida.
- **Argo CD só como exemplo.** O [ApplicationSet](argocd/) cruza clusters e serviços; o CI valida, mas não está aplicado, para o contador não ter dois donos (o pipeline e o Argo CD). Em produção seriam três repositórios: app (código e imagem), charts e gitops (values e clusters). O CI de homologação gravaria a tag no gitops. Em produção, abriria um PR com CODEOWNERS como aprovação, e o CI do app ficaria sem credencial de cluster.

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

No CI, o Ansible passa por lint e pelo Molecule em contêiner, com teste de idempotência, nas roles que podem trancar alguém fora (`deploy_user` e `ssh`). O k0s, o sysctl e os módulos do kernel só foram testados nas VMs.

## Mudanças no app

O enunciado permite alterar o `app.py` com justificativa. Mudei duas coisas e mantive o resto, inclusive rotas e respostas. O `docker-stack.yml` ficou como veio, como referência do que foi migrado.

| Mudança | Por quê | Como verifiquei | Alternativa descartada |
|---|---|---|---|
| Handler de `SIGTERM` que levanta `SystemExit` | Como PID 1 no contêiner, o Python ignora o `SIGTERM`. Cada parada esperava o `SIGKILL`: 10 s no Docker e 30 s no Kubernetes, em todo deploy. O `SystemExit` interrompe o `serve_forever()`; chamar `shutdown()` dentro do handler travaria. | `make image-test`: o `docker stop` termina em menos de 2 s, com código 0. | `STOPSIGNAL SIGINT`, que depende de o runtime respeitar o sinal da imagem; `tini`, um pacote a mais para um app sem processos filhos. |
| `flock` entre processos e um temporário único por gravação | Com duas réplicas no mesmo volume, o `threading.Lock` só serializava as threads de um processo: duas réplicas liam o mesmo valor e uma visita se perdia. O `.tmp` de nome fixo era disputado, e o `os.replace` de uma réplica falhava (502). | [Antes](docs/evidencias/parte3-concorrencia-antes.txt): 20 respostas 502 e 61 visitas perdidas em 400 requisições. [Depois](docs/evidencias/parte3-verify-rollout.txt) (checagem 12): 400 respostas 200, sem perder visitas. | Só documentar o risco; uma réplica só (perde HA, e o `start-first` ainda põe dois pods no volume durante o deploy); Longhorn RWX, que tira o pino do nó mas não resolve a corrida. |

Não precisou mudar no app:

- **Healthcheck:** a stack aponta para `/health`, que responde 404. Em vez de criar a rota, as probes usam o `/healthz` que o app já tinha.
- **Token:** o app continua lendo `API_TOKEN` do ambiente. Quem lê `/run/secrets/api_token` é o [entrypoint](docker/entrypoint.sh), que depois chama o Python com `exec`, para ele ser o PID 1 e receber o sinal direto.

## O que ficou de fora

- **Escalar o volume com Longhorn RWX.** Com Longhorn, as réplicas iriam para nós diferentes, o volume sobreviveria à perda de um worker e daria para usar PDB, `drain` normal e HPA. No chart, a mudança fica no values (`storageClass: longhorn`, `accessMode: ReadWriteMany`); o Longhorn entraria pela plataforma, com `open-iscsi`/`nfs-common` nos nós pela Parte 4. O `flock` continua necessário: o RWX tira o pino do nó, não resolve a corrida, e eu testaria o `flock` sobre o NFS dele antes de migrar. Ficou fora por memória: os workers do lab têm 2 GiB e o Longhorn pede cerca de 500–700 MiB por nó.
- **Egress na NetworkPolicy:** o contador não chama nada, mas fechar a saída exige liberar DNS e cada dependência, serviço a serviço.
- **Promoção por digest:** o pipeline da tag reconstrói a imagem. Promoveria o digest que passou em homologação.
- **HA do controller:** um controller só no lab. Em produção seriam três controllers com balanceador na API.
- **Redirect HTTP → HTTPS** como middleware do Traefik na plataforma, **Gateway API** no lugar do Ingress e um VIP ou balanceador na frente dos workers.

## Riscos

- **Estado em disco:** todo serviço que grava em volume local no Swarm tem um estado por nó. Antes de migrar cada um, verificaria se há dados divergentes nos nós e qual cópia preservar.
- **Healthcheck errado escondido:** o `/health` da stack dava 404 e o Swarm convivia com isso. No Kubernetes a readiness tira o pod do ar, então as probes de cada serviço precisam ser conferidas antes.
- **Rede restrita:** um mirror sem a imagem ou um domínio ausente na allowlist pode travar vários deploys. O lab [registrou o bloqueio no proxy](bootstrap/README.md#o-que-o-lab-pegou). Validaria imagens, charts e redirecionamentos na rede de homologação antes de cada lote.
- **Chart compartilhado:** um erro no template pode afetar vários serviços. O CI valida todos os values; em produção, atualizaria a versão do chart por serviço, começando pelo canário.
- **Rotação de segredo fora do Helm:** o restart do Reloader não tem rollback. Se o token novo quebrar o app, os pods antigos seguem atendendo (`maxUnavailable: 0`), e o alarme é o `progressDeadlineSeconds`.
- **Limites do lab:** o OpenBao roda em modo dev, e o certificado de cliente do k0s não pode ser revogado, só expirar. Em produção, usaria um cofre persistente com autenticação Kubernetes, OIDC para pessoas e o CI sem credencial de cluster. O chart continuaria recebendo apenas o nome da chave.

## Uso de IA

Usei Claude Code (Opus) para escrever e testar a imagem, os pipelines, o chart, as roles e o lab. O Codex revisou os planos. Usei OpenCode para condensar este README e conferir os comandos contra o repositório. Cada trade-off foi escolha minha, antes do código.

O que rejeitei ou corrigi:

- **Imagem:** rejeitei a sugestão de subir sem token e avisar; a imagem falha sem o arquivo. Troquei o `STOPSIGNAL` sugerido por um handler de `SIGTERM` no app. A IA afirmou que o `docker inspect` mostrava o token, o que não acontece.
- **Parte 3:** o plano tinha um chart só do contador; o chart genérico foi pedido meu, pensando nas centenas de serviços. O primeiro exemplo do Argo CD lia os values de produção da `develop`: um merge iria para produção sem tag nem revisor. A resposta com repositórios separados foi minha. Também levei ResourceQuota e LimitRange para a plataforma, que a IA tinha deixado de fora.
- **Revisão antes do PR:** um code review apontou 15 problemas, todos corrigidos. Os mais sérios foram uma NetworkPolicy com `allowFrom: []` que liberava qualquer origem, o `make verify` zerando o contador com o token real e checagens que passavam pelo motivo errado. As primeiras evidências eram da imagem anterior à correção; refiz com a imagem publicada.
- **Storage:** minha primeira ideia para a corrida era ir direto ao Longhorn. Entendi que o RWX não resolve a concorrência, escolhi o `flock` no app e deixei o Longhorn como caminho de escala.
- **Ansible:** mantive o teste de login por uma segunda conexão antes de endurecer o SSH e exigi uma execução do lab do zero, sem intervenção, que achou mais 4 falhas.

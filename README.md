# Desafio DevOps Pleno — contador

Migração de um serviço do Docker Swarm para Kubernetes (k0s): imagem, pipeline, manifests e
preparação dos nós com Ansible. Enunciado original em [`ENUNCIADO.md`](ENUNCIADO.md).

| Parte | Status | Onde |
|---|---|---|
| Lab local (4 VMs Ubuntu 24.04, rede restrita) | ✅ | [`bootstrap/`](bootstrap/README.md) |
| 1 — Imagem | ✅ | [`Dockerfile`](Dockerfile), [`docker/entrypoint.sh`](docker/entrypoint.sh) |
| 2 — Pipeline | ✅ | [`.gitlab-ci.yml`](.gitlab-ci.yml), [`.github/workflows/`](.github/workflows/), [`scripts/`](scripts/) |
| 3 — Kubernetes | ✅ | [`charts/service/`](charts/service/), [`services/`](services/), [`argocd/`](argocd/), `make verify` |
| 4 — Ansible | ✅ | [`ansible/`](ansible/), targets `make ansible-*` |

---

## Parte 1 — Imagem

### Como rodar e verificar

```sh
make image        # build com tag rastreável (scripts/versao.sh, ver Parte 2) e SHA do commit na label
make image-test   # 14 verificações (abaixo)
make image-scan   # trivy: falha se houver CVE HIGH/CRITICAL com correção disponível
make lint         # hadolint + shellcheck

# usando o mirror em vez do Docker Hub
make image REGISTRY=mirror.gcr.io

# rodando à mão
printf 'meu-token' > /tmp/api_token
docker run --rm -p 8080:8080 -v /tmp/api_token:/run/secrets/api_token:ro -v dados:/data contador:<tag>
```

`scripts/test-image.sh` verifica, contra a imagem buildada:

1. **não-root:** `Config.User = 10001:10001` e `id -u` = 10001 dentro do contêiner;
2. **sem segredo não sobe:** arquivo ausente ou vazio → exit 1 com mensagem clara;
3. roda com **rootfs somente leitura**, `--cap-drop ALL` e `no-new-privileges`, gravando só no volume `/data`;
4. **token vem do arquivo:** `POST /reset` com token errado = 401, certo = 200 (o arquivo de teste tem CRLF de propósito);
5. **HEALTHCHECK** chega a `healthy`;
6. **parada rápida:** `docker stop` em < 2 s com exit code 0;
7. **token fora da imagem:** nem em `Config.Env`, nem no `docker history`, nem em nenhum layer
   (o teste extrai o `docker save`, descompacta cada blob e procura o valor falso usado no teste);
8. **rastreabilidade:** label `org.opencontainers.image.revision` com o SHA completo (40 hex).

Resultado da última execução: 14/14 OK. Verificações extras feitas à mão:

| Verificação | Resultado |
|---|---|
| `app.py` **original** (sem handler): `docker stop` | **10,3 s, exit 137** (SIGKILL) |
| `app.py` com handler de SIGTERM | **0,2 s, exit 0** |
| `docker build` sem `VCS_REF` | falha com `erro: --build-arg VCS_REF=<sha do commit> é obrigatório` |
| Digest de `python:3.12-slim-bookworm` no Docker Hub e no `mirror.gcr.io` | idênticos (`sha256:44cf1793…`) |
| Build com `REGISTRY=mirror.gcr.io` | ok |
| trivy 0.58.1 (HIGH/CRITICAL com correção) | 0 |
| hadolint 2.12.0 | sem apontamentos |
| **Controle positivo** da verificação 7: imagem com o token gravado de propósito | o teste acusa `FALHA` (layer e history) — a verificação funciona |
| Cache: 2 builds com `VCS_REF` diferentes | `useradd` e `COPY` saem `CACHED`; só o passo final muda |

### Decisões e trade-offs

| # | Decisão | Por quê | Alternativa descartada |
|---|---|---|---|
| D1 | Base `python:3.12-slim-bookworm` | Tem `sh` para o entrypoint, glibc, conhecida pelo time | Alpine (ganho pequeno, musl); distroless (sem shell, hoje Python 3.13, precisa estar no mirror) |
| D2 | Base fixada por **tag + digest**, `REGISTRY` por build arg | Build reproduzível; o digest é o mesmo no Hub e no mirror | Só tag: dois builds do mesmo commit podem sair diferentes. Custo aceito: atualizar o digest (Renovate/Dependabot) |
| D3 | **Sem segredo, o contêiner não sobe** | O secret é `external` e obrigatório na stack; erro de configuração aparece na hora (restart/CrashLoop) | Subir só com aviso: o serviço funcionaria com `/reset` sempre negando, e o erro passaria despercebido |
| D4 | **Handler de SIGTERM no `app.py`** | Python como PID 1 ignora SIGTERM; cada deploy esperava 10 s (Docker) / 30 s (k8s) e matava com SIGKILL | `STOPSIGNAL SIGINT` (depende do runtime respeitar); `tini` (pacote a mais para um app sem processos filhos) |
| D5 | `HEALTHCHECK` na imagem em `/healthz` | Vale em `docker run` e no Swarm durante a migração; o k8s usa probes próprias | Deixar só no orquestrador |
| D6 | **Sem `VOLUME /data`** | Quem fornece o volume é o orquestrador (volume nomeado no Swarm, PVC no k8s); `VOLUME` cria volume anônimo e não pode ser desfeito em imagens filhas | — |
| D7 | `USER 10001:10001` **numérico** | O k8s só valida `runAsNonRoot` com UID numérico; 10001 não colide com usuários do host | `USER app` (nome) |
| D8 | Tag legível + SHA completo na label OCI, build falha sem SHA | Rastreável até o commit por dois caminhos. Formato revisado na Parte 2 (`1.5.0-rc.3.d743945`) | Tag `latest` ou só versão |

Detalhes que valem explicar:

- **Mudança no `app.py` (D4):** só tratamento de sinal. O enunciado permite alterar o app com
  justificativa: o handler levanta `SystemExit`, o que interrompe o `serve_forever()` na thread
  principal. Chamar `shutdown()` dentro do handler travaria, porque ele espera o próprio loop terminar.
- **Entrypoint:** `exec "$@"` faz o Python virar PID 1 e receber o sinal direto. O token é lido com
  `tr -d '\r'`: segredo criado no Windows (CRLF) quebraria a comparação de forma silenciosa.
- **Código como root e só leitura** (`COPY --chmod=0444/0555`): o processo não consegue alterar o
  próprio código. Só `/data` é do UID 10001.
- **`.dockerignore` em lista branca:** só `app/app.py` e `docker/entrypoint.sh` entram no contexto,
  então nada do repositório (inclusive a chave do lab) vaza para a imagem.
- **`ARG VCS_REF` no fim do Dockerfile:** um `ARG` muda a chave de cache de todo `RUN` depois dele.
  No topo, cada commit novo refaria `useradd` e `COPY`; no fim, só o passo de label muda.
- **Sem `# syntax=docker/dockerfile:1`:** essa diretiva baixa o frontend do BuildKit do Docker Hub, o
  que numa rede restrita também precisaria passar pelo mirror. O BuildKit atual já suporta tudo o que usamos.

### Achados no material recebido

- **Healthcheck da stack quebrado:** o `docker-stack.yml` chama `/health`, mas o app só responde em
  `/healthz`. `urlopen` levanta exceção em 404, então esse healthcheck sempre falharia.
  A imagem já usa `/healthz`; a stack e os manifests serão corrigidos na Parte 3.
- **Token lido uma vez:** o app lê `API_TOKEN` só na inicialização. Rotacionar o segredo exige
  reiniciar os pods (rollout), o que será explicado na Parte 3.

---

## Parte 2 — Pipeline

O `.gitlab-ci.yml` é a entrega. O mesmo fluxo roda de verdade no GitHub Actions
([`pipeline.yml`](.github/workflows/pipeline.yml)), publicando em `ghcr.io/heliofernandes404/contador`.

```
PR/MR para develop  → lint das mensagens de commit e do título (a versão sai delas)
push na develop     → build + push 1.5.0-rc.3.gd743945 → deploy em homologação (automático, só a ponta da develop)
make release        → cria a tag v1.5.0 calculada a partir dos commits
tag v1.5.0          → build + push 1.5.0               → deploy em produção (manual)
```

### Como rodar e verificar

```sh
scripts/versao.sh                # tag da imagem para o commit atual (precisa do cog: mise use -g cocogitto@7.0.0)
make image                       # build local com essa tag
make release                     # só na develop, igual à origin, pede confirmação; cria e envia vX.Y.Z

# contrato de deploy (o que os jobs chamam)
IMAGE=ghcr.io/heliofernandes404/contador KUBE_CONTEXT=<contexto> \
  make deploy AMBIENTE=homologacao IMAGE_TAG=1.5.0-rc.3.gd743945
```

| Verificação | Resultado |
|---|---|
| `versao.sh` em repo descartável: pipeline da tag / feat / fix / `feat!` / só docs depois de release / árvore suja | `1.5.0` / `1.5.0-rc.2.g<sha>` / patch / `2.0.0-rc…` / patch / `…-dirty` |
| `versao.sh` em pipeline da develop com a tag de release já no commit (corrida com o `make release`) | continua RC (`1.5.1-rc.0.g<sha>`): quem decide é a ref que disparou o pipeline |
| `versao.sh` com tags `v2-experimento`, `v1.6.0-rc.1`, tag `v1.5.0;id`, `cog.toml` quebrado, clone raso | as duas primeiras são ignoradas; as outras falham com erro (nada de versão inventada) |
| `make release` em repo descartável | recusa HEAD à frente da origin, arquivo não rastreado e commit que já é release; se o push falha, remove a tag local |
| `publicar-imagem.sh` contra um `registry:2` local: tag livre / rerodar no mesmo commit / tag de outro commit / registry fora do ar | publica / "nada a fazer" / erro / erro (na dúvida, não publica) |
| `ainda-e-ponta.sh`: commit superado na develop | deploy de homologação pulado (o pipeline mais novo faz o dele) |
| `ci-deploy.sh` sem kubeconfig: sem `DEPLOY_SIMULADO` / com `DEPLOY_SIMULADO=true` | falha / aviso de deploy simulado |
| Makefile | `versao.sh` roda uma vez por build (antes ~7); `make lint` não chama o cog; sem cog, erro claro |
| `make deploy` em cluster k3d descartável: tag existente | rollout completo, exit 0, `rollout history` com a versão |
| `make deploy` com tag inexistente | job falha após o timeout; os 2 pods antigos seguem atendendo (`maxUnavailable: 0`) |
| `gitlab-ci-local --list` simulando push na develop / tag `v1.5.0` / MR / outra tag | `build → deploy-homologacao` / `build → deploy-producao (manual)` / `lint-commits` / nada |
| `actionlint`, `shellcheck`, schema do GitLab CI | sem apontamentos |

No GitHub, o repositório não alcança um cluster. Os environments declaram `DEPLOY_SIMULADO=true`, e o passo de deploy
registra um aviso de **deploy simulado** com o comando que rodaria. Sem essa variável, faltar `KUBECONFIG_B64` ou
`KUBE_CONTEXT` **falha** o job: uma variável apagada em produção não pode virar um deploy verde que não aconteceu.
**Atenção:** o `pipeline.yml` só dispara em push na develop e em tag; a primeira execução real no GitHub acontece no merge deste PR.

### Decisões e trade-offs

| # | Decisão | Por quê | Alternativa descartada |
|---|---|---|---|
| D8 | Tag `1.5.0-rc.3.gd743945` na develop, `1.5.0` na tag; SHA completo na label OCI. Quem decide entre RC e release é a ref que disparou o pipeline | Mostra a versão que está sendo preparada, quantos commits desde a última e o commit. Ordena certo no SemVer | `git describe` puro: `1.4.2-3-gabc` é pré-release e ordena **antes** da 1.4.2. Hífen antes do hash: `rc.10-…` ordenaria antes de `rc.3-…`. Sem o `g`, um hash só de dígitos com zero à esquerda seria SemVer inválido |
| D9/D13 | Versão calculada por Conventional Commits com o **Cocogitto** (binário único: lint + cálculo); a tag é criada por uma pessoa (`make release`) | A máquina faz a conta; a pessoa decide quando lançar. Lint e cálculo usam a mesma regra | Arquivo `VERSION` (alguém esquece de subir); semantic-release (Node, tag criada no CI com `GITHUB_TOKEN` não dispara o pipeline de produção) |
| D10 | Build com Docker (`docker:dind` no GitLab), o mesmo `make image` em todo lugar | Igual local, Actions e GitLab | Kaniko (arquivado pelo Google em 2025); BuildKit rootless (outro comando) |
| D11 | O pipeline da tag reconstrói a imagem | Simples e igual ao enunciado; a base fixada por digest (D2) deixa o resultado praticamente igual | Promover a imagem testada em homologação — ver propostas abaixo |
| D23 | **Contrato de deploy**: o job só chama `make deploy AMBIENTE IMAGE_TAG`; hoje `kubectl set image` + `rollout status` | É o que o enunciado sugere, e o job fica vermelho se o pod novo não subir. A Parte 3 troca só `scripts/deploy.sh` | Fechar Helm/ArgoCD antes de analisar a stack (Parte 3) |
| P7 | Produção **manual** | Item 2 "deploy em homologação, automático" × item 3 "deploy em produção, manual". `make release` decide **o que** vai; o clique decide **quando** | Deploy automático na tag |
| — | Tags imutáveis | `publicar-imagem.sh` nunca sobrescreve: mesma tag + mesmo commit na label = nada a fazer (rerodar é seguro); outro commit ou registry sem resposta clara = erro. Ruleset do GitHub impede apagar/mover tags `v*` | Sobrescrever a tag ao rerodar o pipeline |
| P8 | Só "merge commit" no repo + lint do título | Squash trocaria os commits checados pelo título do PR, e a versão sairia errada sem aviso | Squash merge |

Detalhes que valem explicar:

- **`GIT_DEPTH: 0`** no GitLab: o clone raso padrão (20 commits) quebraria o `git describe`; o script falha alto nesse caso.
- **Versão calculada uma vez**: o build grava `IMAGE_TAG` num `dotenv` e os deploys usam esse valor (não recalculam).
- **`resource_group`** (GitLab) e **`concurrency`** (Actions): um deploy por ambiente por vez. Eles não ordenam por commit,
  então homologação só implanta a ponta da develop (`ainda-e-ponta.sh`): um build antigo que termina depois não sobrescreve o novo.
- **Credenciais**: kubeconfig por environment (variável File no GitLab, secret no Actions), nunca no repositório.
  No Actions o `GITHUB_TOKEN` tem leitura por padrão; só o build pede `packages: write`.
- **Rede restrita**: imagens dos jobs via `BASE_REGISTRY` (mirror) e o binário do cog via `COG_URL`, conferido por sha256.

### Propostas para a conversa técnica (não implementadas)

Discuti estas ideias e deixei fora do código por escopo; são a minha posição:

- **Promover em vez de reconstruir**: produção rodaria exatamente o digest testado em homologação. O pipeline da develop
  registraria um "carimbo" no commit (digest + homologação ok) e o pipeline da tag promoveria esse digest.
- **Modelo de branch**: `develop` como tronco e produção = tags (nenhum passo muda o SHA entre homologação e release).
  Hotfix sai da última tag (`hotfix/*`), passa por homologação e volta para a develop.
- **GitOps com ArgoCD**: o job de deploy só gravaria a versão num repositório de estado e o ArgoCD aplicaria;
  o CI não teria credencial de cluster. Exemplo pronto na Parte 3 ([`argocd/`](argocd/), D18).
- **Repositórios separados** (app / chart / estado): ciclos de vida e donos diferentes, um pipeline não trava o outro.
  Aqui tudo fica num repo porque o enunciado pede um, mas cortado nesses limites.
- **Vários clusters**: o enunciado fala de dezenas de **nós** (Parte 4), não de clusters. Se existir um cluster por
  regional do DECEA (CINDACTA I–IV, CRCEA-SE), com principal e contingência, a produção iria cluster por cluster.

### Riscos

- **Runner privilegiado** para o dind: um job comprometido tem mais alcance. Para runner compartilhado, BuildKit rootless.
- **Aprovação de environment no GitLab é Premium**: no plano gratuito, a proteção é `when: manual` + tags `v*` e branch
  `develop` protegidas (variáveis protegidas só chegam a refs protegidas).
- **Corrida no push da tag**: a checagem "já existe" antes do push não é atômica; a garantia real é regra de imutabilidade no registry.
- **`make release` não confere o pipeline**: ele exige que o commit esteja na origin, mas não que o deploy em homologação tenha passado. Conferir antes de lançar (com mais tempo: consultar o status do commit pela API).

## Parte 3 — Kubernetes

O `docker-stack.yml` virou um **chart Helm genérico** ([`charts/service/`](charts/service/)) + os values do contador
([`services/contador/`](services/contador/)). O chart não sabe nada do contador: com centenas de serviços saindo do
Swarm, serviço novo = uma pasta de values, sem template novo. Roda no k0s do lab (3 VMs, criado pela Parte 4).

```
charts/service/                    chart genérico, versão própria (chart-vX.Y.Z)
  values.yaml                      padrões seguros da plataforma (todos os serviços herdam)
  values.schema.json               contrato das chaves: erro de digitação ou "enabled" faltando = helm falha
services/contador/
  values.yaml                      a stack de produção traduzida
  homologacao/values.yaml          só o que muda (mensagem e host)
  producao/values.yaml
clusters/decea-prd-cindacta1-01.yaml   o que roda em cada cluster e com qual versão do chart (exemplo, R5)
argocd/                            exemplo de ApplicationSet (não aplicado, ver D18)

ordem dos values: chart → services/contador/values.yaml → services/contador/<ambiente>/values.yaml → tag do pipeline
```

### Como rodar e verificar

Pré-requisito: o lab da Parte 4 de pé (`make lab-from-scratch` faz tudo, do zero até aqui). Ferramentas com versão
fixa no [`mise.toml`](mise.toml) (helm 4, kubectl, kubeconform).

```sh
make lab-kubeconfig                         # kubeconfigs do lab em bootstrap/.kube/ (0600, fora do git)
make lab-deploy IMAGE_TAG=<tag do GHCR>     # = make deploy AMBIENTE=producao com o deployer restrito do lab
make verify                                 # checagens 1–7 (só leitura: pode rodar em qualquer ambiente)
make verify-rollout                         # checagens 8–12 (mexe no cluster e nos dados; só lab)

make chart-lint                             # chart × todos os services/<svc>/<ambiente> + clusters/ + argocd/, sem cluster (CI)
make deploy AMBIENTE=homologacao IMAGE_TAG=<tag>   # o contrato da Parte 2, sem mudança (IMAGE e KUBE_CONTEXT no ambiente)
```

| # | `make verify` | `make verify-rollout` |
|---|---|---|
| 1 | release `deployed`, Deployment 2/2 | — |
| 2 | `https://contador.exemplo.local` pelos **dois** nós, certificado conferido com a CA (sem `-k`) | — |
| 3 | contador incrementa; 20 requisições chegam às 2 réplicas | — |
| 4 | `POST /reset`: sem token 401, token errado 401 (o token certo não é usado: zeraria o contador) | — |
| 5 | Secret criado pelo ExternalSecret (cofre), montado em `/run/secrets/api_token`; nenhum `API_TOKEN` no manifest | — |
| 6 | non-root 10001, rootfs só leitura, sem capabilities, limits 500m/128M, probes, start-first | — |
| 7 | NetworkPolicy declarada | — |
| 8 | — | `rollout restart` com requisição a cada 0,1 s: **0 erros**; contador continua depois dos pods novos (volume) |
| 9 | — | token girado no cofre → ESO → Reloader → rollout, **0 erros**: token velho 401, novo 200; depois volta o original (restaurado mesmo se algo falhar) |
| 10 | — | `make deploy` com tag inexistente: job falha, o `helm history` mostra a revisão `failed` + o rollback, **0 erros** durante tudo |
| 11 | — | pod em outro namespace não alcança o Service (bloqueado, com endpoints prontos atrás) |
| 12 | — | 400 requisições, 16 em paralelo nos dois nós: todas 200 e o contador sobe **exatamente** +401 |

Saída de uma execução do zero (`make lab-from-scratch`, 13m32s, imagem `1.4.3-rc.86.g90e64ad` publicada pelo pipeline):
[verify](docs/evidencias/parte3-verify.txt), [verify-rollout](docs/evidencias/parte3-verify-rollout.txt) e a
[corrida antes do flock](docs/evidencias/parte3-concorrencia-antes.txt) (R1).

### Da stack para o Kubernetes

| Stack (Swarm) | Kubernetes | Observação |
|---|---|---|
| `image: registry.exemplo.local/contador:1.4.2` | `image.repository` + `image.tag` do pipeline | GHCR público (Parte 2); em produção, registry interno ou mirror |
| `environment` | `env` | a mensagem muda por ambiente |
| `secrets: contador_api_token` (external) → `api_token` | ExternalSecret → Secret montado em `/run/secrets/api_token` | mesmo caminho: o entrypoint da imagem não muda. O valor nunca passa pelo git |
| `volumes: contador_dados` (`driver: local`) | PVC RWO (`local-path`) | **muda o comportamento** (D3) |
| `networks: traefik-public` | Service ClusterIP + NetworkPolicy (só pods do Traefik) | não existe rede overlay; o isolamento vira política |
| `healthcheck` em `/health` | startup + readiness `/healthz`, liveness TCP | a stack apontava para `/health`, que dá **404**: o serviço nunca ficaria saudável |
| `start_period: 10s` | startupProbe 2 s × 5 | |
| `replicas: 2` | `replicas: 2` | |
| `update_config: parallelism 1, order start-first` | `maxSurge: 1`, `maxUnavailable: 0` | equivalente direto |
| `failure_action: rollback` | `helm upgrade --rollback-on-failure` | volta imagem **e** config, como o Swarm |
| `limits: cpus 0.50, memory 128M` | `limits: 500m / 128M` + `requests` | o k8s agenda por `requests`; a stack não tinha. `128M` igual, não `128Mi` |
| labels do Traefik (`Host`, `websecure`, `tls`, porta 8080) | Ingress `contador.exemplo.local` + Certificate (cert-manager) | TLS emitido e renovado pelo cluster |
| SIGTERM do Swarm | `preStop sleep 5` + grace 30 s | sem isso, o rolling update dá 502 na janela até o Traefik tirar o pod |
| (usuário 10001 da imagem) | securityContext completo, sem token da API no pod | |

### Decisões e trade-offs

| # | Decisão | Por quê | Alternativa descartada |
|---|---|---|---|
| D1/D15 | **Chart Helm genérico** + values por serviço | Centenas de serviços: o template é escrito uma vez; cada serviço é só configuração. Helm traz rollback e histórico | Chart só do contador (não escala); library chart + chart fino por serviço (cada um ainda versionado à parte); YAML puro/Kustomize (sem rollback, cópia de template por serviço); chart público genérico (dependência de fora, esconde as decisões) |
| D16 | Values em `services/<svc>/` + **uma pasta por ambiente** | Cada pasta vira uma Application no ArgoCD sem configurar nada; o deploy de hoje lê as mesmas pastas | Arquivo por ambiente; repo organizado por ambiente (o serviço fica espalhado) |
| D19 | **Seguro por padrão e explícito**: securityContext, probes, resources e sem token da API sempre ligados; `ingress`, `persistence`, `externalSecret`, `networkPolicy` **sem valor padrão** (o schema obriga declarar) | Lendo só o values do serviço dá para saber tudo o que ele usa. Desligar proteção fica escrito no values e aparece no review | Tudo opcional (cada serviço de um jeito); tudo fixo (serviço sem volume não cabe) |
| D17 | Versão do chart **manual** no `Chart.yaml`, tag `chart-vX.Y.Z` (`make chart-release`), CI falha se o chart mudar sem subir a versão | Um chart serve todos os serviços: ele não pode andar com a versão de um app. Com a versão fixada, migrar o chart vira canário | Mesma versão do app; sem versão |
| D3 | **2 réplicas + 1 PVC RWO** (local-path) | Migração com menos alteração. Mas **muda o comportamento**: hoje, com `driver: local`, cada nó do Swarm tem o **seu** contador (a produção já é incoerente). Aqui o contador é um só e as 2 réplicas ficam no nó do volume | 1 réplica (perde HA e start-first); StatefulSet (reproduz a incoerência). **Para escalar:** Longhorn RWX (abaixo) ou estado fora do pod (Redis/banco) |
| R1 | **Trava entre processos no app** (`flock` + temporário único): a única mudança no `app.py` | Duas réplicas no mesmo arquivo: o `threading.Lock` só vale dentro de um processo, e o `.tmp` tinha nome fixo. Reproduzido no lab com 400 requisições concorrentes: **20 × 502** (`os.replace` sem o arquivo) e **61 visitas perdidas**; dava até para corromper o valor. Depois: 400/400 com 200 e nenhuma perdida (checagem 12). Vale também para RWX: o Longhorn sozinho **não** resolve a corrida, só tira o pino do nó | Só documentar; 1 réplica |
| D4 | cert-manager, **Certificate explícito** no chart (validade, renovação, issuer à vista), CA da plataforma | `.local` não tem ACME. O certificado é renovado pelo cluster; o `verify` confere a cadeia de verdade | openssl no make (sem renovação); annotation no Ingress (esconde a validade) |
| D5 | Traefik, DaemonSet com `hostPort` 80/443 nos workers | É o Ingress da stack (os labels viram Ingress); equivale ao routing mesh do Swarm | ingress-nginx (aposentado); Gateway API (proposta abaixo) |
| D6 | **External Secrets + Reloader**; cofre simulado com OpenBao (modo dev) | Rotação sem passo manual (checagem 9). O chart só sabe o **nome** da chave; trocar o cofre muda a store da plataforma, não o serviço. Reloader em `reloadStrategy: annotations`: no modo padrão ele grava uma variável no contêiner, que um ArgoCD com `selfHeal` desfaria a cada rotação (a checagem 9 confere que o contêiner não muda) | Secret criado pelo make; Sealed Secrets (rotação = commit) |
| D7 | `helm upgrade --install --rollback-on-failure`, timeout 3m | É o `failure_action: rollback`: volta imagem e config, e o job fica vermelho (checagem 10) | Só falhar o job (o cluster ficaria na revisão quebrada, ainda atendendo pelos pods antigos) |
| D8 | O contrato `make deploy AMBIENTE IMAGE_TAG` **não mudou**; só o corpo de `scripts/deploy.sh` | O pipeline da Parte 2 continua igual. Chart, values e imagem vêm do mesmo commit | `kubectl set image` (mudança de config não chegaria pelo pipeline) |
| D11 | Namespace, ResourceQuota, LimitRange e RBAC são da **plataforma** (Ansible); o chart só cria recursos dentro do namespace | Teto por serviço definido por quem opera o cluster; o app não aumenta a própria quota | Quota no chart do app |
| D12 | readiness `/healthz` (503 se `/data` não grava), liveness **TCP** | Volume com problema tira o pod do Ingress sem reiniciar em loop; liveness reinicia só processo travado. `GET /` incrementa o contador, não serve de probe | Probe igual nos dois (volume ruim = restart infinito) |
| D20 | Dois kubeconfigs: **deployer** (Role só no namespace `contador`) para `make deploy`/`verify`; **admin** só para `verify-rollout` | O deploy roda com o privilégio que o CI teria. Se o chart tentar criar algo fora do namespace, o deploy falha no lab | Admin para tudo |
| D18 | **ArgoCD só como exemplo** ([`argocd/`](argocd/)): AppProject + ApplicationSet cruzando `clusters/*.yaml` × serviços, chart fixado em `chart-v*` por serviço e cluster, validados no CI, **não aplicados** | Mostra que o layout serve ao ArgoCD sem criar um segundo dono para o contador (pipeline × ArgoCD) | Instalar e implantar no lab (dois donos, contrato da Parte 2 muda) |

**ArgoCD e o portão de produção (D18b):** o exemplo aponta para **repositórios separados**, que é como seria em
produção: `app` (código e imagem), `charts` (chart genérico, tags `chart-v*`) e `gitops` (as pastas `services/`,
o único estado que o ArgoCD lê, com `clusters/`). Homologação: o CI grava a tag direto. Produção: o CI **abre um PR** no `gitops`, e
CODEOWNERS + revisão obrigatória são a aprovação. O CI do app perde a credencial de cluster. Os repositórios do
exemplo não existem; aqui tudo fica num repo só porque o enunciado pede um, já cortado nesses limites.

**Regras específicas por serviço (R4):** cada tipo de diferença tem um lugar, para o chart genérico não virar um
monstro de flags:

| Diferença | Onde resolve |
|---|---|
| Valor (porta, host, memória, probe) | values do serviço |
| Recurso opcional comum (volume, ingress, segredo) | `enabled` |
| Algo que **1** serviço precisa (ConfigMap, sidecar, migração antes de subir) | válvulas de escape: `command`/`args`, `initContainers`, `sidecars`, `extraVolumes`/`extraVolumeMounts`, `extraObjects` |
| Algo que **3 ou mais** precisam | vira chave oficial do chart (versão nova, D17) |
| Outro formato de workload (worker, CronJob, StatefulSet) | outro chart da família, com helpers compartilhados (library chart) |
| Serviço realmente único | chart próprio, como exceção, pelo mesmo ArgoCD |

As válvulas não furam as garantias da D19: sidecars e initContainers **herdam o securityContext** padrão (o que o
item declarar vence, campo a campo, e fica escrito no values) e exigem `resources`; `extraObjects` só aceita os tipos
que a Role do deployer e o AppProject liberam, sempre no namespace da release, e **nunca Secret** (segredo vem do
cofre). `command` substitui o ENTRYPOINT da imagem (no contador, é ele que lê o token), por isso o padrão é `args`. Um
serviço fictício ([`charts/service/ci/escape-values.yaml`](charts/service/ci/escape-values.yaml)) exercita todas no
`chart-lint`, e passou num dry-run no servidor com o deployer restrito.

**Camada por cluster (R5):** com várias regionais, cada cluster escolhe o que roda.
[`clusters/<cluster>.yaml`](clusters/) traz o id (`<org>-<ambiente>-<regional>-<seq>`), o ambiente, a região, os
serviços daquele cluster e a **versão do chart de cada um** (canário do chart: homologação sobe primeiro). O
ApplicationSet cruza clusters × serviços (matrix). Os mesmos identificadores vão como **labels externos** em todas as
métricas (o agente da plataforma roda como DaemonSet, um por nó), então alerta e dashboard agrupam por cluster e
regional sem cada serviço saber onde roda. Cluster não é nó: as máquinas são do inventário do Ansible, e escolher nó é
label do nó + `nodeSelector`/`affinity` no values. O `chart-lint` valida os arquivos (id = nome do arquivo, labels
iguais ao cluster, serviço e ambiente existentes, versão `chart-vX.Y.Z`). Hoje, um cluster só: o `make deploy` não lê.

**Nomes:** pastas, arquivos, chaves de values e alvos do `make` em inglês; comentários e documentação em português.
`homologacao`/`producao` ficam como estão (são o contrato `AMBIENTE=` da Parte 2).

### Achados no caminho

- **Pod velho ainda atende depois do `rollout status`.** No preStop (5 s) o pod em Terminating segue recebendo do
  Traefik. É o que deixa o rollout sem erro, mas o teste de rotação pegou o token antigo sendo aceito por alguns
  segundos. O `verify-rollout` espera os pods velhos saírem antes de testar.
- **kube-router rejeita em vez de descartar**: o bloqueio da NetworkPolicy aparece como "connection refused", não
  timeout. Para não confundir com "Service sem pod", a checagem confere os endpoints prontos.
- **`--set image.tag=1.10`** viraria o número `1.1`: o deploy usa `--set-string`.
- **Deployment criado fora do Helm** (o `kubectl set image` da Parte 2 presumia um): o `deploy.sh` detecta e para com
  os dois caminhos de migração única (adotar com `--take-ownership` se o selector bater; senão apagar e recriar).
  Adotar recurso de outro dono fica como decisão humana.
- **Code review (xhigh) antes do PR** achou 15 pontos, todos corrigidos. Os mais sérios: NetworkPolicy com
  `allowFrom: []` liberava **qualquer origem** (agora o schema exige pelo menos uma), a corrida da R1, o `make verify`
  zerando o contador com o token real, e checagens que passavam pelo motivo errado (rollback sem conferir o histórico,
  "timed out" do kubectl contado como bloqueio).

### O que ficou de fora

- **Para escalar: Longhorn RWX.** É o caminho para tirar o contador (e todo serviço com estado em disco) do nó do
  volume:

  | Hoje (local-path RWO) | Com Longhorn RWX |
  |---|---|
  | as 2 réplicas presas ao nó do volume | réplicas em nós diferentes (`topologySpreadConstraints` no values) |
  | nó do volume cai = app fora | volume replicado em outro nó; o pod sobe lá |
  | sem PDB (`drain` do nó travaria) | PDB `minAvailable: 1` e `drain` normal |
  | sem HPA (réplicas não saem do nó) | HPA possível |

  No chart, o volume muda só no values do serviço (`persistence.storageClass: longhorn`, `accessMode: ReadWriteMany`;
  PDB e HPA entram como chaves novas do chart, versão nova); o
  Longhorn entra pela plataforma (k0s `extensions.helm`, como os outros charts), com `open-iscsi`/`nfs-common` nos nós
  pela role `base` da Parte 4. O `flock` da R1 continua necessário: o RWX do Longhorn é NFSv4 por baixo e não resolve
  a corrida, só o pino do nó (testar o `flock` sobre ele antes de migrar). Ficou fora daqui por memória: os workers do
  lab têm 2 GiB (1,1–1,4 livres) e o Longhorn pede ~500–700 MiB por nó; produção pede 3 nós para 3 réplicas do volume.
- **Egress na NetworkPolicy**: o app não chama nada, mas fechar a saída exige liberar DNS e cada dependência por serviço.
- **Redirect HTTP → HTTPS**: a stack só tinha `websecure`, então HTTP dá 404 como hoje. Seria um middleware do Traefik
  na plataforma, para todos os serviços.
- **Gateway API** no lugar do Ingress; **VIP/balanceador** (keepalived, MetalLB, F5) na frente dos workers em vez de
  apontar o DNS para os nós.
- **Pull secret** para registry privado, entregue pelo mesmo External Secrets.

### Riscos (dezenas de serviços parecidos)

- **Estado em volume local**: todo serviço que grava em disco no Swarm tem a mesma armadilha do contador (um estado
  por nó hoje, réplicas presas a um nó amanhã). Precisa de inventário antes de migrar, serviço a serviço.
- **Healthcheck errado escondido**: o `/health` da stack dava 404 e o Swarm convivia com isso. No Kubernetes a
  readiness tira o pod do ar. Conferir as probes de cada serviço antes de migrar.
- **Chart genérico é ponto único**: um bug no template chega a todos os serviços. Por isso versão fixa, schema e
  `chart-lint` contra **todos** os values no CI; migrar a versão serviço a serviço.
- **Rollout pelo Reloader não passa pelo Helm**: um token novo que quebra o app não volta sozinho. Os pods antigos
  seguem (`maxUnavailable: 0`) e o alarme é o `progressDeadlineSeconds`.
- **Cofre do lab é dev** (em memória, token raiz): em produção, cofre real com auth por Kubernetes (a ServiceAccount
  própria de cada serviço já existe para isso).
- **Certificados de cliente do k0s não são revogáveis**: kubeconfig vazado vale até expirar (30 dias aqui). Em
  produção, OIDC para pessoas e o CI sem credencial de cluster (GitOps).

---

## Parte 4 — Ansible

Playbook que transforma um Ubuntu 24.04 "como entregue" em nó do cluster k0s ([`ansible/`](ansible/)).
Testado em VMs (ver **Como testei**); o lab e a rede restrita simulada estão documentados à parte em
[`bootstrap/README.md`](bootstrap/README.md).

| O enunciado pede | Como ficou |
|---|---|
| Usuário de operação com chave SSH e `sudo` | role `deploy_user`: conta `deployer` (usada pelo Ansible) + contas nominais; chaves com `exclusive`; sudo do grupo `ops`, validado com `visudo` |
| SSH sem senha e sem root | role `ssh_hardening`: drop-in `00-hardening.conf` (vence qualquer outro), conferido pelo valor **efetivo** (`sshd -T`) e por uma tentativa real de login por senha |
| Instalar o que o nó precisa | role `base` (módulos `overlay`/`br_netfilter`, sysctl, swap off) + role `k0s` (binário com sha256 fixo; o containerd vem no k0s) |
| Idempotente | `make ansible-idempotency` roda tudo de novo e **falha** se algo mudar, falhar ou ficar inalcançável |
| Dezenas de nós: um primeiro, verificar, depois o resto | `make ansible-canary` → `make ansible-verify` → `make ansible-rollout` (lotes que se verificam, abaixo) |

### Como rodar e verificar

```sh
make ansible-deps         # Ansible, linters e coleções em versão travada (uv.lock)
make -C bootstrap up      # lab: VMs + a rede restrita simulada (ver bootstrap/README.md)

make ansible-canary       # controller + 1 worker (servidor novo ou já preparado: a conexão é detectada sozinha)
make ansible-verify       # critério para seguir (só leitura; LIMIT=cluster para todos)
make ansible-rollout      # demais workers, em lotes que se verificam
make ansible-platform     # plataforma do cluster para a Parte 3 (issuers, cofre, local-path, namespace com quota)
make ansible-idempotency  # roda tudo de novo; falha se changed/failed/unreachable > 0

make lab-from-scratch     # APAGA as VMs e faz tudo acima sem intervenção
make ansible-lint ansible-molecule   # o que o CI roda (workflow "ansible")
```

**Um nó, verificar, depois o resto, com dezenas de nós:** o grupo `canary` recebe a mudança primeiro e uma pessoa decide
seguir (`make ansible-verify`). O resto vai com `serial: [1, 5, "20%"]` e `max_fail_percentage: 0`: cada lote termina
com a mesma verificação (sshd efetivo, k0s ativo, nó Ready, pods do sistema prontos, charts sem erro) e **um nó que
falha para tudo**, sem tocar os lotes seguintes.

**Servidor recém-entregue numa passada só, frota mista incluída:** cada play testa (ssh local) se a chave do
`deployer` entra; se não entra, o nó é novo e a conexão usa o usuário de entrega. Na mesma execução: cria o deployer →
testa login e `sudo` numa **conexão nova** → passa a conectar como deployer → endurece o SSH → remove o usuário de
entrega. Somar 2 nós novos a um cluster de 48 é só rodar de novo.

### Como testei

Em VMs Ubuntu 24.04 (KVM), não em contêiner. `make lab-from-scratch` apaga o lab e refaz tudo **sem intervenção**
em ~11 min ([resumo](docs/evidencias/parte4-lab-from-scratch.txt)):

| Verificação | Resultado |
|---|---|
| canário → verificação → resto → plataforma | todos `failed=0`; cada lote passou na verificação |
| `make ansible-idempotency` | **`changed=0`** em todos os hosts |
| `sshd -T`, antes / depois | `passwordauthentication`, `kbdinteractiveauthentication`, `permitrootlogin`: `yes` / `no` ([antes](docs/evidencias/parte4-sshd-antes.txt), [depois](docs/evidencias/parte4-sshd-depois.txt)) |
| login por senha (como root) | `Permission denied (publickey)`: o servidor só oferece chave |
| cluster | 2 workers `Ready`, pods do sistema e da plataforma `Running` ([evidência](docs/evidencias/parte4-cluster.txt)) |
| molecule (`deploy_user`, `ssh_hardening`) em contêiner, também no CI | converge + idempotência + verificação; o `00-` vence um baseline inseguro |
| `ansible-lint` (profile `production`), `yamllint`, `syntax-check` | sem apontamentos |

As execuções do zero pegaram falhas que o teste sobre um lab já existente escondia (sessão viva no `userdel`, token
de join apagado cedo demais, frota mista, unreachable derrubando o play...). Cada uma virou correção no código; a lista
está em [`bootstrap/README.md`](bootstrap/README.md#o-que-o-lab-pegou).

### Decisões e trade-offs

| # | Decisão | Por quê | Alternativa descartada |
|---|---|---|---|
| D1 | k0s pelo binário oficial com versão e **sha256 fixos** (`get_url`) | Cada passo visível no playbook; o checksum também detecta drift de versão (baixa de novo e reinicia) | `curl get.k0s.sh \| sh` (script remoto sem conferência); k0sctl (tira do playbook o que o enunciado quer ver; fica como opção para upgrades em escala) |
| D2 | Uma role por responsabilidade (`deploy_user`, `ssh_hardening`, `base`, `k0s`, `platform`, `node_checks`), `main.yml` só orquestra, playbooks finos | Cada role se explica sozinha; `ssh_hardening` e `deploy_user` servem também para servidores fora do cluster | Uma role grande |
| D3 | Canário + lotes em rampa com verificação por lote | Com dezenas de nós, "o resto de uma vez" multiplica o estrago de um defeito que só aparece em 1 a cada 10 | Só `--limit` (o resto sem trava); só `serial` (sem pausa humana no primeiro nó) |
| D4 | SSH: drop-in **`00-`** + validação + reload; checagem pelo valor **efetivo** | O sshd fica com o primeiro valor lido e o `Include` vem no topo do `sshd_config`: o `00-` vence drop-ins de terceiros, e editar o arquivo principal **não teria efeito** | Apagar drop-ins alheios; `lineinfile` no `sshd_config` |
| D4 | Ordem que não tranca ninguém: cria o deployer → **nova conexão** como deployer (`ssh` local: login + `sudo -n`) → só então endurece | Se o login novo falhar, nada foi endurecido. O teste é um `ssh` de verdade, fora da conexão do Ansible (em nó novo, o `set_fact` do usuário de entrega venceria as `vars` do teste) | Endurecer sem testar |
| D5 | 1 controller + workers; a role **recusa** um 2º controller | Sem token `--role=controller`, um 2º controller subiria **outro cluster** e passaria na própria verificação. Produção: 3 controllers (etcd com quórum) + balanceador na API | HA no lab (2 GiB por VM não cabe) |
| D6 | Token de join **sob demanda e curto** (1h), só para worker pendente, apagado depois que o kubelet tem a própria credencial | Nenhuma credencial de longa duração em disco; rerodar não cria token | Token guardado no controller |
| D7 | Só o mínimo, persistido: `overlay`, `br_netfilter`, `ip_forward`, `bridge-nf-call-*`, swap off; `k0s sysinfo` na verificação | Cada item tem um porquê (kube-router e kubelet) | Lista genérica de hardening |
| D8 | `deployer` (o usuário de operação, usado pelo Ansible) + **contas nominais**, sudo pelo grupo | Log e sudo mostram **quem** fez. `exclusive` nas chaves (o play falha se a lista do deployer estiver vazia); revogação por lista explícita | Só uma conta compartilhada |
| D9 | Rede restrita: proxy, mirror de imagens e CA da organização entram como **parâmetros** do inventário (apt, k0s, containerd) | O playbook não presume internet; trocar de ambiente é mudar o inventário. No lab, o `bootstrap/` fornece os três | Presumir saída direta para a internet |
| D10 | Testes: VMs + `make ansible-idempotency` + molecule no CI para `deploy_user` e `ssh_hardening` | As VMs provam o todo; o molecule protege a cada PR as roles que podem trancar alguém fora | Molecule para k0s/sysctl (teste falso em contêiner) |
| D11 | Usuário de entrega detectado e removido **na mesma passada** | Não sobra conta com sudo sem dono, e frota mista funciona sem `--limit` à mão | Duas passadas com `-e` (quebrava nos nós já preparados) |

**Nomes:** identificadores, nomes de tasks e alvos do `make` em inglês; comentários e documentação em português.

**Plataforma** (decisões da Parte 3 que caem aqui): o **próprio k0s** instala Traefik, cert-manager, External Secrets,
Reloader e OpenBao (`extensions.helm`, versões fixas no inventário); o manifest deployer do k0s aplica issuers, store
do cofre, local-path e o namespace `contador` com ResourceQuota e LimitRange.

### O que ficou de fora

- **Ciclo de vida em escala**: k0sctl ou um playbook de upgrade com `drain`/`uncordon` por lote; lotes por região ou
  rack em vez de porcentagem; tolerância de 1–2% em centenas de nós.
- **Identidade**: com várias pessoas e dezenas de nós, FreeIPA/SSSD ou certificados SSH por CA em vez de listas de chaves.
- **Worker de um cluster antigo**: um worker com `kubelet.conf` de um controller **reconstruído** não entra de novo
  sozinho (o join é pulado); reconstruir o controller exige `k0s reset` nos workers.

### Riscos

- **Credencial no controlador do Ansible**: a chave do `deployer` dá sudo em toda a frota; em produção, num cofre e
  com certificados SSH de curta duração.
- **Volume local**: com local-path, os pods do app ficam presos ao nó do volume (ver Parte 3, D3).

---

## Uso de IA

Ferramentas: **Claude Code** (Claude Opus) como assistente principal e **Codex** como revisor independente
dos planos. Processo adotado em cada parte: o Claude lê o enunciado, escreve um plano com as decisões
e alternativas, o Codex revisa o plano, e **eu escolho cada trade-off** antes de qualquer código.
Os planos e minhas escolhas ficam registrados fora do repositório, nas minhas notas.

| Parte | O que a IA fez | O que eu decidi, corrigi ou rejeitei |
|---|---|---|
| Lab (`bootstrap/`) | Claude escreveu o script de VMs com libvirt e cloud-init e diagnosticou o ufw bloqueando o DHCP da bridge nova. Um agente auxiliar apontou que a imagem do Ubuntu já vem com login por senha desligado, o que tornaria inútil o teste da Parte 4 | Escolhi 3 VMs (depois a 4ª, de saída, para provar a rede restrita). Pedi o baseline de SSH inseguro para o teste da Parte 4 provar algo |
| Parte 1 | Claude escreveu o plano D1–D8, o Dockerfile, o entrypoint e os testes. O Codex corrigiu fatos do plano: distroless hoje é Python 3.13, digest igual no mirror não é garantido, `$(cat)` remove todas as quebras finais, layers do `docker save` vêm comprimidos | **D3:** troquei "avisar e subir" (sugestão do Claude) por **falhar sem o token**. **D4:** troquei `STOPSIGNAL` (sugestão do Claude) por **handler no app**, seguindo o Codex. **D8:** a tag com versão + hash foi ideia minha |
| Revisão do PR #2 | Me ajudou a elaborar os trade-offs e fez o trabalho manual. Me guiou num tour arquivo por arquivo | Revisei linha por linha, critiquei os pontos que achei fracos e pedi ajustes. Na revisão apareceram e foram corrigidos: o `ARG VCS_REF` no topo do Dockerfile invalidava o cache a cada commit; o `grep -q` com `pipefail` escondia o token em layers grandes (reproduzido com 50 MB); a IA afirmou que o `docker inspect` mostrava o token (não mostra); a contagem de testes estava errada (14, não 15) |
| Parte 2 | Claude escreveu o plano, os scripts e os pipelines, e testou cada peça (repo descartável, k3d, gitlab-ci-local). O Codex revisou o plano. Um revisor independente (Claude Opus, contexto limpo) achou: Parte 3 decidida cedo demais, ordenação SemVer quebrada a partir de `rc.10`, deploy de tag inexistente, `GIT_DEPTH`. Agentes auxiliares apontaram: chore sem versão nova, pipeline verde sem deploy real, squash merge quebrando a versão | **Tag RC** com versão calculada (ideia minha, no lugar do `git describe`). **Cocogitto** (escolhi por ser binário único; voltei a ele depois de considerar semantic-release). **`make release`** e o carimbo de homologação (ideias minhas; o carimbo ficou como proposta). Rejeitei o monorepo do cog depois do teste mostrar que ele não sobe a versão do app. **Mantive produção manual** depois de rediscutir a leitura do enunciado. Aceitei o contrato mínimo de deploy e levei Helm/ArgoCD para a Parte 3 |
| Parte 3 (`charts/`, `services/`, `argocd/`) | Claude escreveu o plano D1–D20, o chart, os scripts de deploy e de verificação, e testou no lab (pegou o pod velho atendendo no preStop e o REJECT do kube-router). O Codex revisou o plano. Um code review (Claude, xhigh) achou 15 pontos antes do PR, entre eles a corrida entre réplicas pior do que o plano dizia. Agentes auxiliares apontaram que o primeiro exemplo do ArgoCD lia os values de produção da `develop` (merge iria para produção sem tag nem revisor) e que as evidências eram da imagem antes da correção | O **chart genérico** foi pedido meu (o plano tinha um chart só do contador), pensando nas centenas de serviços. Escolhi pasta por ambiente, `enabled` **obrigatório** no schema (mais explícito), o deployer com Role só no namespace e o ArgoCD como exemplo. A resposta ao furo de produção (**repositórios separados**, portão no PR do repo de estado) foi minha. Discordei de deixar ResourceQuota/LimitRange de fora e os levei para a plataforma. Longhorn RWX + `flock` como caminho para escalar o volume foi ideia minha. Quis ir direto ao Longhorn para a corrida; entendi que ele não resolve a concorrência e escolhi o `flock` no desafio, com o Longhorn registrado como o caminho de escala. Decidi atualizar as evidências só depois do merge, com a imagem publicada |
| Parte 4 (`ansible/`, lab) | Claude escreveu as roles, o fluxo canário, a VM de saída (squid + Harbor) e a rede isolada; diagnosticou no lab cada falha da tabela acima. Codex revisou o plano (apontou que `serial` não pausa para verificar, risco de lockout no SSH e que a memória era hipótese a medir). Agentes auxiliares apontaram que o Harbor não controla quais imagens entram e que o lab precisava de uma execução do zero antes do PR | Escolhi binário + sha256 em vez de k0sctl, canário + lotes em rampa, `deployer` + contas nominais, Harbor (mais próximo do real) em vez de só squid, e a **passada única** com detecção. Rejeitei a ideia do Codex de tirar a plataforma do Ansible (decisão da Parte 3). Exigi a execução do zero sem intervenção, que achou 4 falhas a mais |

# Desafio DevOps Pleno — contador

Migração de um serviço do Docker Swarm para Kubernetes (k0s): imagem, pipeline, manifests e
preparação dos nós com Ansible. Enunciado original em [`ENUNCIADO.md`](ENUNCIADO.md).

| Parte | Status | Onde |
|---|---|---|
| Lab local (4 VMs Ubuntu 24.04, rede restrita) | ✅ | [`bootstrap/`](bootstrap/README.md) |
| 1 — Imagem | ✅ | [`Dockerfile`](Dockerfile), [`docker/entrypoint.sh`](docker/entrypoint.sh) |
| 2 — Pipeline | ✅ | [`.gitlab-ci.yml`](.gitlab-ci.yml), [`.github/workflows/`](.github/workflows/), [`scripts/`](scripts/) |
| 3 — Kubernetes | ⏳ | |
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
  o CI não teria credencial de cluster. App-of-apps para centenas de serviços. Depende da Parte 3.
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

## Parte 4 — Ansible

Playbook que transforma um Ubuntu 24.04 "como entregue" em nó do cluster k0s, **numa rede restrita**:
os nós não têm saída para a internet; apt, binário do k0s e charts passam por um proxy com allowlist,
e as imagens vêm de um mirror (Harbor). Tudo foi testado no lab de VMs ([`bootstrap/`](bootstrap/README.md)).

```
                    internet
                       ▲  (só a VM de saída sai)
        ┌──────────────┴───────────────┐
        │ desafio-egress                │  squid :3128 (allowlist de domínios)
        │                              │  Harbor :443 (proxy cache: docker.io, ghcr.io, quay.io, registry.k8s.io)
        └──────────────┬───────────────┘
                       │ desafio-net: gateway existe, mas não encaminha para fora (como um firewall)
      ┌────────────────┼────────────────┐
  desafio-cp1      desafio-w1        desafio-w2
  controller k0s   worker (canário)  worker
```

### Como rodar e verificar

```sh
make ansible-deps                       # Ansible, linters e coleções em versão travada (uv.lock)
make -C bootstrap up                    # VMs do lab

# servidor recém-entregue ou já preparado, tanto faz: cada host detecta com quem conectar
make ansible-egress          # proxy + Harbor
make ansible-canary        # controller + 1 worker
make ansible-verify      # critério para seguir (só leitura)
make ansible-rollout          # demais workers, em lotes que se verificam
make ansible-platform     # issuers, cofre, local-path, namespace com quota
make ansible-idempotency   # roda tudo de novo; falha se changed > 0

make lab-from-scratch                        # APAGA as VMs e faz tudo acima sem intervenção
make ansible-lint ansible-molecule      # o que o CI roda (workflow "ansible")
```

**"Aplicar em um nó, verificar, depois o resto", com dezenas de nós:** o grupo `canary` recebe a mudança primeiro e
uma pessoa decide seguir (`make ansible-verify`). O resto vai com `serial: [1, 5, "20%"]` e
`max_fail_percentage: 0`: cada lote termina com a mesma verificação (sshd efetivo, k0s ativo, nó Ready, pods do sistema
prontos, charts sem erro, sem saída direta para a internet) e **um nó que falha para tudo**, sem tocar os lotes seguintes.

**Primeiro acesso numa passada só, frota mista incluída:** cada play testa (ssh local) se a chave do `deployer` entra;
se não entra, o nó é novo e a conexão usa o usuário de entrega. Na mesma execução: cria o deployer → testa login e sudo
numa **conexão nova** → passa a conectar como deployer → endurece o SSH → remove o usuário de entrega. Somar 2 nós novos
a um cluster de 48 é só rodar de novo.

### Verificação (testado no lab)

`make lab-from-scratch` (apaga as VMs e refaz tudo, **sem intervenção**) passou em 11 min. Resumo em
[`docs/evidencias/parte4-lab-from-scratch.txt`](docs/evidencias/parte4-lab-from-scratch.txt):

| Etapa | Resultado |
|---|---|
| `ansible-egress` → `ansible-canary` → `ansible-verify` → `ansible-rollout` → `ansible-platform` | todos `failed=0`; cada lote de workers passou na verificação |
| `ansible-idempotency` (tudo de novo) | **`changed=0` nos 4 hosts** |
| `sshd -T` no nó, antes / depois | `passwordauthentication`, `kbdinteractiveauthentication`, `permitrootlogin`: `yes` / `no` ([antes](docs/evidencias/parte4-sshd-antes.txt), [depois](docs/evidencias/parte4-sshd-depois.txt)) |
| login por senha (como root) a partir do controlador do Ansible | `Permission denied (publickey)`: o servidor só oferece chave |
| nó do cluster: saída direta / proxy para `github.com` / proxy para `google.com` | sem rota / `200` / `TCP_DENIED/403` no `access.log` do squid ([evidência](docs/evidencias/parte4-rede-restrita.txt)) |
| imagens dos pods (sistema e plataforma) | todas vindas do Harbor; nenhum nó tem saída para os registries |
| cluster | 2 workers `Ready`, 20 pods `Running` (sistema + plataforma); memória 43% e 36% ([evidência](docs/evidencias/parte4-cluster.txt)) |
| molecule (`deploy_user`, `ssh`) em contêiner, também no CI | converge + idempotência + verificação; `00-` vence o baseline inseguro |
| `ansible-lint` (profile `production`), `yamllint`, `syntax-check` | sem apontamentos |

### Decisões e trade-offs

| # | Decisão | Por quê | Alternativa descartada |
|---|---|---|---|
| D1 | k0s pelo binário oficial com versão e **sha256 fixos** (`get_url`), controller e depois workers | Cada passo visível no playbook; o checksum também detecta drift de versão (baixa de novo e reinicia) | `curl get.k0s.sh \| sh` (script remoto sem conferência, não funciona na rede restrita); k0sctl (tira do playbook o que o enunciado quer ver; fica como opção para upgrades em escala) |
| D2 | Uma role por responsabilidade (`deploy_user`, `ssh_hardening`, `base`, `k0s`, `egress`, `lab_ca`, `platform`, `node_checks`), playbooks finos, convenções de um repositório Ansible que eu já opero (FQCN, prefixo de role, handlers com `listen`, lint `production`) | Cada role se explica sozinha; `ssh` e `deploy_user` servem também para servidores fora do cluster | Uma role grande |
| D3 | Canário + lotes em rampa com verificação por lote | Com dezenas de nós, "o resto de uma vez" multiplica o estrago de um defeito que só aparece em 1 a cada 10 | Só `--limit` em duas execuções (o resto sem trava); só `serial` (sem pausa humana no primeiro nó) |
| D4 | SSH: drop-in **`00-hardening.conf`** + validação + reload; checagem pelo valor **efetivo** (`sshd -T`) | O sshd fica com o primeiro valor lido e o `Include` vem no topo do `sshd_config`: o `00-` vence o `01-lab-baseline-inseguro.conf`, e editar o arquivo principal **não teria efeito** | Apagar o baseline (num servidor real há drop-ins que você não conhece); `lineinfile` no `sshd_config` |
| D4 | Ordem que não tranca ninguém: cria o deployer → **nova conexão** como deployer (`ssh` local: login + `sudo -n`) → só então endurece | Se o login novo falhar, nada foi endurecido. O teste é um `ssh` de verdade, fora da conexão do Ansible: em nó novo, o `set_fact` do usuário de entrega venceria as `vars` do teste e ele passaria sem testar nada (achado do code-review) | Endurecer na mesma passada sem testar |
| D5 | 1 controller + 2 workers; a role **recusa** um 2º controller | Cabe no lab; o desenho de produção é 3 controllers dedicados (etcd com quórum) + balanceador na API + workers. Sem o token `--role=controller`, um 2º controller subiria **outro cluster** e passaria na própria verificação, por isso o `assert` | HA no lab (2 GiB por VM com etcd + plataforma não cabe) |
| D6 | Token de join **sob demanda e curto** (`--expiry=1h`), só para worker pendente, apagado depois que o kubelet tem a própria credencial | Nenhuma credencial de longa duração em disco; rerodar não cria token | Token guardado no controller |
| D7 | Só o mínimo, persistido: `overlay`, `br_netfilter`, `ip_forward`, `bridge-nf-call-*`, swap off; `k0s sysinfo` na verificação | Cada item tem um porquê (kube-router e kubelet) | Lista genérica de hardening |
| D8 | `deployer` (o "usuário de operação" do enunciado, usado pelo Ansible) + **contas nominais** para pessoas, sudo pelo grupo `ops` | Log e sudo mostram **quem** fez. Chaves com `exclusive` (o play falha se a lista do deployer estiver vazia); revogação por lista explícita | Conta compartilhada só |
| D9 | local-path-provisioner | Leve para nós de 2 GiB; com nós maiores, Longhorn (volume replicado e RWX) | OpenEBS (mesmo resultado, mais peças) |
| D10 | Rede restrita **provada de ponta a ponta**: rede isolada + VM de saída com squid (allowlist) e **Harbor** (proxy cache) | Mais perto do produto real: pega falhas que um mirror "de mentira" esconderia (ver abaixo) | Só parametrizar URLs e testar com internet |
| D11 | Testes: lab de VMs + `make ansible-idempotency` + molecule (contêiner) para `deploy_user` e `ssh` no CI | O lab prova o todo; o molecule protege a cada PR as roles que podem trancar alguém fora | Molecule para k0s/sysctl (teste falso em contêiner) |
| D12 | Usuário de entrega (`bootstrap`) detectado e removido **na mesma passada**, depois que a conexão já é a do deployer | Não sobra conta com sudo sem dono, e frota mista funciona sem `--limit` à mão | Duas passadas com `-e` (quebrava nos nós já preparados); manter o `bootstrap` |

**Nomes:** identificadores, nomes de tasks e alvos do `make` em inglês; comentários e documentação em português.

Plataforma (decisões da Parte 3 que caem aqui): o **próprio k0s** instala Traefik (DaemonSet com `hostPort` 80/443, o
routing mesh do Swarm), cert-manager, External Secrets, Reloader e OpenBao (`extensions.helm`, versões fixas por
cluster no inventário); o manifest deployer do k0s aplica issuers, store do cofre, local-path e o namespace `contador`
com ResourceQuota e LimitRange. O app (Parte 3) só instala o próprio chart.

### O que o lab pegou (e o código corrigiu)

Cada item virou correção no código; os quatro últimos só apareceram no `make lab-from-scratch` (servidores recém-entregues):

| Falha | Causa | Correção |
|---|---|---|
| `userdel: user bootstrap is currently used by process` | sessão viva da conexão anterior | revogar encerra as sessões antes |
| worker em loop: `token file not found` | `k0s install worker` só registra o serviço; ele lê o token ao subir | token apagado só depois do `kubelet.conf` |
| nó sem `INTERNAL-IP`, kube-router em CrashLoop | sem rota padrão o kubelet não descobre o IP | `--node-ip` explícito |
| `dial tcp 10.96.0.1:443: network is unreachable` | sem rota padrão o kernel recusa o IP de serviço antes do kube-proxy | o DHCP do lab entrega um gateway que bloqueia (como um firewall real) |
| Harbor fora do ar depois de reboot | contêineres sobem antes do `harbor-log` (syslog) e saem com 128 | unidade systemd que sobe o conjunto depois do docker |
| `unsupported registry type quay` | Harbor não tem proxy cache do tipo quay | quay como registry v2 genérico |
| chart do External Secrets não instala (`Forbidden`) | `charts.external-secrets.io` redireciona para `external-secrets.io`, fora da allowlist (o squid registrou o 403) | domínio liberado; a verificação passou a olhar charts com erro, porque o k0s não tenta de novo sozinho |
| primeiro acesso de um worker novo falha no controller | o token é criado no controller com o usuário de entrega, que lá já não existe (frota mista) | tarefas delegadas ao controller entram sempre como deployer |
| `REMOTE HOST IDENTIFICATION HAS CHANGED` | VMs recriadas, chaves antigas no `known_hosts` pessoal de quem roda | `known_hosts` só do lab (`accept-new`), apagado no `make destroy` |
| play dos controllers encerra logo no início | um unreachable, **mesmo ignorado**, encerra play com `any_errors_fatal` | a detecção da conexão virou um `ssh` local (código de saída, nenhum evento de falha) |
| lote reprovado no primeiro acesso | (modelo antigo, de duas passadas) o usuário de entrega ainda tinha sudo na verificação | virou a passada única (D12) |

### Propostas e o que ficou de fora

- **Controle de quais imagens entram**: o Harbor controla **por onde** as imagens passam, não **quais** (projetos de cache
  públicos e sem filtro). Em produção: política de admissão (Kyverno/Gatekeeper: só o registry interno, imagens
  assinadas), scan obrigatório no Harbor ("prevent vulnerable images") e projetos restritos por robot account.
- **Ciclo de vida em escala**: k0sctl ou um playbook de upgrade com `drain`/`uncordon` por lote; lotes por região ou rack
  em vez de porcentagem (falha numa regional não atinge outra); tolerância de 1–2% em centenas de nós.
- **Identidade**: com várias pessoas e dezenas de nós, FreeIPA/SSSD ou certificados SSH emitidos por uma CA em vez de
  listas de chaves.
- **Airgap completo**: bundle de imagens do k0s (`k0s airgap`) e mirror de charts, sem proxy nenhum.
- **Cofre real**: OpenBao em modo dev guarda em memória e usa token raiz (só lab); produção usa o cofre da organização
  com auth por Kubernetes.

### Limitações conhecidas

- **Upgrade do Harbor é manual**: trocar `egress_harbor_version` baixa o instalador novo, mas o Harbor que roda não é
  reinstalado (o instalador não é idempotente para upgrade; em produção, seguir o procedimento de upgrade do Harbor
  com backup do banco).
- **Worker de um cluster antigo**: um worker que ainda tem `kubelet.conf` de um controller **reconstruído** (CA nova)
  não entra de novo sozinho: o join é pulado e o nó não fica Ready. Reconstruir o controller exige limpar os workers
  (`k0s reset`).
- **Certificados do lab** (CA e Harbor): reemitidos quando faltam menos de 30 dias, a cada execução de `ansible-egress`;
  sem execução periódica, ninguém renova. Em produção, cert-manager ou a renovação da CA interna.

### Riscos

- **Volume local**: com local-path, os pods do app ficam presos ao nó do volume (ver Parte 3).
- **Harbor como ponto único**: se a VM de saída cai, nenhum nó novo puxa imagem. Produção: Harbor em HA ou réplica por regional.
- **Credencial do lab**: a CA do lab e as senhas geradas ficam em `bootstrap/.pki` (fora do git, só na máquina do operador).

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
| Parte 4 (`ansible/`, lab) | Claude escreveu as roles, o fluxo canário, a VM de saída (squid + Harbor) e a rede isolada; diagnosticou no lab cada falha da tabela acima. Codex revisou o plano (apontou que `serial` não pausa para verificar, risco de lockout no SSH e que a memória era hipótese a medir). Agentes auxiliares apontaram que o Harbor não controla quais imagens entram e que o lab precisava de uma execução do zero antes do PR | Escolhi binário + sha256 em vez de k0sctl, canário + lotes em rampa, `deployer` + contas nominais, Harbor (mais próximo do real) em vez de só squid, e a **passada única** com detecção. Rejeitei a ideia do Codex de tirar a plataforma do Ansible (decisão da Parte 3). Exigi a execução do zero sem intervenção, que achou 4 falhas a mais |

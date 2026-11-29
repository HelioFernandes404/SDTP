# bootstrap — laboratório local com VMs

Infra de apoio, **fora do escopo do enunciado**: sobe 4 VMs Ubuntu 24.04 (KVM/libvirt) para testar o
playbook da Parte 4 em servidores reais (não em contêineres) e **simula a rede restrita** da organização:
os nós do cluster não têm rota para a internet; só a VM de saída, que faz o papel do proxy e do mirror de
imagens que a organização já teria. A Parte 4 só recebe esses endereços por parâmetro.

```
                    internet
                       ▲  (só a VM de saída sai)
        ┌──────────────┴───────────────┐
        │ desafio-egress               │  squid :3128 (allowlist de domínios)
        │                              │  Harbor :443 (proxy cache: docker.io, ghcr.io, quay.io, registry.k8s.io)
        └──────────────┬───────────────┘
                       │ desafio-net: gateway existe, mas não encaminha para fora (como um firewall)
      ┌────────────────┼────────────────┐
  desafio-cp1      desafio-w1        desafio-w2
  controller k0s   worker (canário)  worker
```

| VM            | papel                                    | IP                              |
|---------------|------------------------------------------|---------------------------------|
| desafio-egress | proxy (squid) + mirror (Harbor), 4 GiB   | 192.168.150.5 + NAT (`default`) |
| desafio-cp1   | controller k0s                           | 192.168.150.11                  |
| desafio-w1    | worker (canário)                         | 192.168.150.21                  |
| desafio-w2    | worker                                   | 192.168.150.22                  |

## Requisitos

`libvirt` (`qemu:///system`, usuário no grupo `libvirt`), `virt-install`, `qemu-img`, `xorriso`, `curl`.
Não precisa de sudo: os discos são criados no pool `default` via `virsh vol-*`.

Se o host usa **ufw**, libere as bridges uma vez (o script avisa qual falta; a da rede `default` é a `virbr0`):

```sh
sudo ufw allow in on virbr-desafio
sudo ufw route allow in on virbr-desafio
sudo ufw route allow out on virbr-desafio
```

## Uso

```sh
make up        # rede + imagem base + VMs; espera SSH/cloud-init, gera inventory.ini e configura a VM de saída
make egress    # só a VM de saída (squid + Harbor), com o Ansible do projeto (egress/)
make status
make ssh VM=desafio-cp1
make down      # desliga
make destroy   # apaga VMs, discos e rede (mantém a imagem base no pool)
```

Tudo é idempotente: `make up` de novo não recria nada que já existe.

## Como verificar

```sh
ansible -i inventory.ini all -m ping

# rede restrita: o nó NÃO sai para a internet; a VM de saída sai
./bootstrap.sh ssh desafio-w1    'curl -sI --max-time 5 https://github.com || echo SEM-INTERNET'
./bootstrap.sh ssh desafio-egress 'curl -sI --max-time 5 https://github.com | head -1'

# baseline inseguro do SSH (antes da Parte 4): espera-se "yes" nas três linhas
ansible -i inventory.ini all -b -m shell \
  -a 'sshd -T | grep -E "^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin) "'
```

## Decisões

- **Ubuntu "cru":** o cloud-init só cria o usuário temporário `bootstrap` com chave SSH.
  Usuário de operação, endurecimento do SSH e k0s são papel do playbook (Parte 4), para que ele
  seja testado contra um servidor recém-entregue.
- **Baseline de SSH propositalmente inseguro:** a imagem oficial do Ubuntu já vem com login por
  senha desligado, então um teste do playbook passaria mesmo sem ele fazer nada. O cloud-init grava
  `/etc/ssh/sshd_config.d/01-lab-baseline-inseguro.conf` ligando senha, keyboard-interactive e root.
  O `01-` importa: o sshd usa o **primeiro** valor que lê e percorre `sshd_config.d` em ordem
  alfabética, então esse arquivo vence o `60-cloudimg-settings.conf` da imagem. O playbook da
  Parte 4 precisa levar isso em conta (um arquivo com nome "maior" seria ignorado em silêncio).
- **Rede própria isolada** (`desafio-net`, `192.168.150.0/24`, sem `forward`) com IP fixo por MAC:
  inventário previsível, e os nós não alcançam a internet (nem resolvem nomes externos), como na rede
  restrita do enunciado. O host continua chegando às VMs por SSH. Um lab antigo com a rede em NAT é
  redefinido sozinho no `make up` (com as VMs desligadas).
- **VM de saída com 2 placas:** `lan0` na rede do lab e `wan0` na `default` do libvirt (NAT). É o
  único caminho para fora. O playbook [`egress/`](egress/) configura nela:
  - **squid** com allowlist de domínios (apt, GitHub, repositórios dos charts): domínio fora da lista é
    negado e aparece como `TCP_DENIED/403` no `access.log` ([evidência](../docs/evidencias/parte4-rede-restrita.txt));
  - **Harbor** v2.15.5 como proxy cache de imagens, com HTTPS de uma CA do lab (`egress/roles/lab_ca`,
    reemitida perto de vencer ou quando os nomes mudam), um projeto por registry público;
  - uma unidade systemd que sobe o Harbor depois do docker (sem ela, o Harbor não volta de um reboot).
- **Por que um Harbor de verdade** em vez de só um proxy: mais perto do produto real, e pegou falhas que um
  mirror "de mentira" esconderia (abaixo).
- **Nós sem pacotes no cloud-init:** sem internet, o apt falharia no primeiro boot. Tudo chega depois
  pelo Ansible, via proxy.
- **Overlay qcow2** sobre uma imagem base única: cada VM nasce em segundos e ocupa pouco disco.
- **Chaves SSH exclusivas do lab** (`.ssh/`, fora do git): `id_ed25519` (usuário de entrega
  `bootstrap`), `deployer_ed25519` e `example_person_ed25519` ("chaves da equipe" que o Ansible
  autoriza). Nenhuma chave pessoal é injetada.
- **Shell + virt-install em vez de Terraform/Vagrant:** menos dependências e cada linha é explicável.

## O que o lab pegou

As execuções do zero (`make lab-from-scratch`, na raiz) pegaram falhas que um teste sobre um lab já existente
escondia. Cada uma virou correção no código:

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

## Limitações e riscos do lab

- **Upgrade do Harbor é manual**: trocar `egress_harbor_version` baixa o instalador novo, mas não reinstala o Harbor
  que roda (em produção: procedimento de upgrade do Harbor, com backup do banco).
- **Harbor controla por onde as imagens entram, não quais**: os projetos de cache são públicos e sem filtro. Num
  ambiente real: política de admissão (Kyverno/Gatekeeper: só o registry interno, imagens assinadas), scan
  obrigatório ("prevent vulnerable images") e projetos restritos por robot account.
- **Ponto único**: se a VM de saída cai, nenhum nó puxa imagem nova. Na organização: mirror em HA ou por regional.
- **Segredos do lab** (CA, senhas do Harbor, token do cofre): gerados no primeiro uso em `.pki/`, fora do git.

- **Kubeconfigs do lab** (`make lab-kubeconfig`): `.kube/deployer.yaml` (Role só no namespace do app) e `.kube/admin.yaml`, 0600, fora do git. Certificado de cliente do k0s, 30 dias, não revogável.

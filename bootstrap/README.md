# bootstrap — laboratório local com VMs

Sobe 4 VMs Ubuntu 24.04 (KVM/libvirt) para testar o cluster k0s e o playbook Ansible
num ambiente parecido com servidores reais, e não em contêineres, **numa rede restrita**:
os nós do cluster não têm rota para a internet; só a VM de saída (proxy + mirror) tem.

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
make up        # rede + imagem base + VMs; espera SSH/cloud-init e gera inventory.ini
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
  único caminho para fora; o Ansible configura nela o proxy e o mirror de imagens (Parte 4).
- **Nós sem pacotes no cloud-init:** sem internet, o apt falharia no primeiro boot. Tudo chega depois
  pelo Ansible, via proxy.
- **Overlay qcow2** sobre uma imagem base única: cada VM nasce em segundos e ocupa pouco disco.
- **Chaves SSH exclusivas do lab** (`.ssh/`, fora do git): `id_ed25519` (usuário de entrega
  `bootstrap`), `deployer_ed25519` e `example_person_ed25519` ("chaves da equipe" que o Ansible
  autoriza). Nenhuma chave pessoal é injetada.
- **Shell + virt-install em vez de Terraform/Vagrant:** menos dependências e cada linha é explicável.

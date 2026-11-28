#!/usr/bin/env bash
# Sobe/derruba o laboratório de VMs (KVM/libvirt) usado para testar k0s e Ansible.
#
# Uso: ./bootstrap.sh {up|down|destroy|status|inventory|ssh <vm>}
#
# Tudo é idempotente: rodar "up" duas vezes não recria o que já existe.
# Discos ficam no pool do libvirt (vol-create/vol-upload), então não precisa de sudo.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.env
source "$HERE/config.env"

CACHE="$HERE/.cache"
KEY="$HERE/.ssh/id_ed25519"
INVENTORY="$HERE/inventory.ini"
VIRSH=(virsh -q -c "$LIBVIRT_URI")

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERRO:\033[0m %s\n' "$*" >&2; exit 1; }

# Colunas: nome vcpus ram disco mac ip mac_wan
nodes() { echo "$NODES" | awk 'NF==7'; }

need() {
  for c in virsh virt-install qemu-img xorriso curl sha256sum ssh-keygen; do
    command -v "$c" >/dev/null || die "comando '$c' não encontrado"
  done
}

# Chaves exclusivas do lab (fora do git): id_ed25519 = usuário de entrega (bootstrap);
# deployer e pessoa_exemplo = "chaves da equipe" que o Ansible (Parte 4) autoriza nos nós.
ensure_key() {
  local f
  mkdir -p "$(dirname "$KEY")"
  for f in "$KEY" "$(dirname "$KEY")/deployer_ed25519" "$(dirname "$KEY")/pessoa_exemplo_ed25519"; do
    [[ -f "$f" ]] && continue
    log "gerando chave SSH do lab em $f"
    ssh-keygen -q -t ed25519 -N '' -C "desafio-lab-$(basename "$f" _ed25519)" -f "$f"
  done
}

BRIDGE=$(sed -n "s/.*<bridge name='\([^']*\)'.*/\1/p" "$HERE/libvirt/$NET_NAME.xml")
wan_bridge() { "${VIRSH[@]}" net-dumpxml "$WAN_NET" | sed -n "s/.*<bridge name='\([^']*\)'.*/\1/p"; }

# Hosts com ufw (ex.: Omarchy) bloqueiam DHCP/DNS/forward em bridges novas;
# sem isso as VMs sobem mas nunca recebem IP.
check_firewall() {
  systemctl is-active -q ufw 2>/dev/null || return 0
  local b falta=0
  for b in "$BRIDGE" "$(wan_bridge)"; do
    [[ -n "$b" ]] || continue
    grep -q -- "-i $b -j ACCEPT" /etc/ufw/user.rules 2>/dev/null && continue
    falta=1
    cat >&2 <<EOF
AVISO: ufw ativo e sem regra para a bridge $b. As VMs não vão pegar IP.
       Libere uma vez com:
         sudo ufw allow in on $b
         sudo ufw route allow in on $b
         sudo ufw route allow out on $b
EOF
  done
  return "$falta"
}

net_diverge() {
  local atual; atual=$("${VIRSH[@]}" net-dumpxml --inactive "$NET_NAME")
  grep -q '<forward' <<<"$atual" && return 0
  grep -q 'option:router' "$HERE/libvirt/$NET_NAME.xml" && ! grep -q 'option:router' <<<"$atual" && return 0
  return 1
}

# Alguma VM DO LAB ligada? (outras VMs do host não importam)
lab_rodando() {
  local name
  while read -r name _; do
    [[ "$("${VIRSH[@]}" domstate "$name" 2>/dev/null)" == "running" ]] && return 0
  done < <(nodes)
  return 1
}

net_active() { [[ "$("${VIRSH[@]}" net-info "$1" | awk '/^Active:/{print $2}')" == "yes" ]]; }

ensure_network() {
  # A definição do arquivo precisa vencer a de um lab antigo (com NAT, ou sem o gateway no DHCP).
  # Redefine se a rede existente diverge nesses pontos e nenhuma VM está ligada.
  if "${VIRSH[@]}" net-info "$NET_NAME" &>/dev/null && net_diverge; then
    if net_active "$NET_NAME"; then
      lab_rodando && die "a definição da rede $NET_NAME mudou; rode 'make down' e depois 'make up'"
      "${VIRSH[@]}" net-destroy "$NET_NAME" >/dev/null
    fi
    log "redefinindo rede $NET_NAME (isolada, gateway sem saída para a internet)"
    "${VIRSH[@]}" net-undefine "$NET_NAME" >/dev/null
  fi
  if ! "${VIRSH[@]}" net-info "$NET_NAME" &>/dev/null; then
    log "definindo rede $NET_NAME"
    "${VIRSH[@]}" net-define "$HERE/libvirt/$NET_NAME.xml" >/dev/null
  fi
  local n
  for n in "$NET_NAME" "$WAN_NET"; do
    "${VIRSH[@]}" net-info "$n" &>/dev/null || die "rede $n não existe no libvirt"
    net_active "$n" && continue
    log "iniciando rede $n"
    "${VIRSH[@]}" net-start "$n" >/dev/null
  done
}

# Envia um arquivo local para um volume do pool (cria o volume se não existir).
upload_vol() {
  local file=$1 vol=$2 fmt=$3
  "${VIRSH[@]}" vol-info "$vol" --pool "$POOL" &>/dev/null && return
  local size; size=$(stat -c %s "$file")
  "${VIRSH[@]}" vol-create-as "$POOL" "$vol" "$size" --format "$fmt" >/dev/null
  "${VIRSH[@]}" vol-upload "$vol" "$file" --pool "$POOL"
}

ensure_base_image() {
  "${VIRSH[@]}" vol-info "$BASE_VOL" --pool "$POOL" &>/dev/null && return
  mkdir -p "$CACHE"
  local img; img="$CACHE/$(basename "$IMG_URL")"
  if [[ ! -f "$img" ]]; then
    log "baixando $(basename "$img")"
    curl -fL --progress-bar -o "$img.part" "$IMG_URL"
    mv "$img.part" "$img"
  fi
  log "conferindo SHA256"
  curl -fsSL "$IMG_SUMS_URL" | grep " \*\?$(basename "$img")\$" | sed 's/\*//' \
    | (cd "$CACHE" && sha256sum -c -) || die "checksum não confere; apague $img e rode de novo"
  log "enviando imagem base para o pool $POOL"
  upload_vol "$img" "$BASE_VOL" qcow2
}

make_seed() {
  local name=$1 mac=$2 wan_mac=$3 dir="$CACHE/seed-$1"
  mkdir -p "$dir"
  sed -e "s|__HOSTNAME__|$name|g" \
      -e "s|__BOOT_USER__|$BOOT_USER|g" \
      -e "s|__SSH_PUBKEY__|$(cat "$KEY.pub")|g" \
      "$HERE/cloud-init/user-data.tpl" > "$dir/user-data"
  printf 'instance-id: %s\nlocal-hostname: %s\n' "$name" "$name" > "$dir/meta-data"
  local files=("$dir/user-data" "$dir/meta-data")
  rm -f "$dir/network-config"
  if [[ "$wan_mac" != "-" ]]; then
    sed -e "s|__LAN_MAC__|$mac|g" -e "s|__WAN_MAC__|$wan_mac|g" \
        "$HERE/cloud-init/network-config-wan.tpl" > "$dir/network-config"
    files+=("$dir/network-config")
  fi
  xorriso -as mkisofs -quiet -V cidata -J -r -o "$dir/seed.iso" "${files[@]}" 2>/dev/null
  echo "$dir/seed.iso"
}

create_vm() {
  local name=$1 cpus=$2 ram=$3 disk=$4 mac=$5 wan_mac=$6
  if "${VIRSH[@]}" dominfo "$name" &>/dev/null; then
    log "$name já existe; garantindo que está ligada"
    [[ "$("${VIRSH[@]}" domstate "$name")" == "running" ]] || "${VIRSH[@]}" start "$name" >/dev/null
    return
  fi
  log "criando $name ($cpus vCPU, ${ram} MiB, $disk)"
  "${VIRSH[@]}" vol-create-as "$POOL" "$name.qcow2" "$disk" --format qcow2 \
    --backing-vol "$BASE_VOL" --backing-vol-format qcow2 >/dev/null
  upload_vol "$(make_seed "$name" "$mac" "$wan_mac")" "$name-seed.iso" raw
  local wan=()
  [[ "$wan_mac" == "-" ]] || wan=(--network "network=$WAN_NET,mac=$wan_mac,model=virtio")

  virt-install --connect "$LIBVIRT_URI" --noautoconsole --quiet \
    --name "$name" --vcpus "$cpus" --memory "$ram" \
    --osinfo ubuntu24.04 --import \
    --disk "vol=$POOL/$name.qcow2,bus=virtio" \
    --disk "vol=$POOL/$name-seed.iso,device=cdrom" \
    --network "network=$NET_NAME,mac=$mac,model=virtio" "${wan[@]}" \
    --channel unix,target.type=virtio,target.name=org.qemu.guest_agent.0 \
    --graphics none --console pty,target.type=serial
}

wait_ssh() {
  local name=$1 ip=$2
  printf '    aguardando SSH em %s (%s) ' "$name" "$ip"
  local cred
  for _ in $(seq 1 90); do
    for cred in "${CREDS[@]}"; do
      if ssh -n -i "${cred#*:}" "${SSH_OPTS[@]}" "${cred%%:*}@$ip" 'cloud-init status --wait >/dev/null 2>&1; true' 2>/dev/null; then
        echo ok; return
      fi
    done
    printf '.'; sleep 2
  done
  echo; die "$name não respondeu por SSH"
}

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ConnectTimeout=3 -o BatchMode=yes)
# Credenciais tentadas em ordem: o usuário de entrega (VM recém-criada) e, depois que a Parte 4
# remove o bootstrap, a conta de automação.
CREDS=("$BOOT_USER:$KEY" "deployer:$(dirname "$KEY")/deployer_ed25519")

# Primeira credencial que entra na VM (user:chave).
cred_for() {
  local ip=$1 cred
  for cred in "${CREDS[@]}"; do
    ssh -n -i "${cred#*:}" "${SSH_OPTS[@]}" "${cred%%:*}@$ip" true 2>/dev/null && { echo "$cred"; return; }
  done
  die "nenhuma credencial do lab entra em $ip"
}

# Inventário de conferência do lab (o do Ansible da Parte 4 é ansible/inventory/lab_hosts.yml).
# Cada VM com a credencial que entra nela agora: usuário de entrega antes da Parte 4, deployer depois.
write_inventory() {
  local grupo name ip cred
  {
    echo "# Gerado por bootstrap/bootstrap.sh — não editar à mão."
    for grupo in saida controllers workers; do
      echo "[$grupo]"
      while read -r name ip; do
        cred=$(cred_for "$ip")
        echo "$name ansible_host=$ip ansible_user=${cred%%:*} ansible_ssh_private_key_file=${cred#*:}"
      done < <(nodes | awk -v g="$grupo" '(g == "saida" && $7 != "-") || (g == "controllers" && $1 ~ /-cp[0-9]+$/) \
                                          || (g == "workers" && $1 ~ /-w[0-9]+$/) {print $1, $6}')
      echo
    done
    echo "[all:vars]"
    echo "ansible_ssh_common_args='-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null'"
  } > "$INVENTORY"
  log "inventário escrito em $INVENTORY"
}

cmd_up() {
  need
  "${VIRSH[@]}" net-info "$WAN_NET" &>/dev/null || die "rede $WAN_NET do libvirt não existe (a VM de saída usa ela como NAT); crie-a ou ajuste WAN_NET"
  check_firewall || die "ajuste o firewall e rode de novo"
  ensure_key; ensure_network; ensure_base_image
  while read -r name cpus ram disk mac _ wan_mac; do
    create_vm "$name" "$cpus" "$ram" "$disk" "$mac" "$wan_mac"
  done < <(nodes)
  while read -r name _ _ _ _ ip _; do wait_ssh "$name" "$ip"; done < <(nodes)
  write_inventory
  cmd_status
}

cmd_down() {
  while read -r name _; do
    [[ "$("${VIRSH[@]}" domstate "$name" 2>/dev/null)" == "running" ]] || continue
    log "desligando $name"; "${VIRSH[@]}" shutdown "$name" >/dev/null
  done < <(nodes)
}

cmd_destroy() {
  while read -r name _; do
    if "${VIRSH[@]}" dominfo "$name" &>/dev/null; then
      log "removendo $name"
      "${VIRSH[@]}" destroy "$name" &>/dev/null || true
      "${VIRSH[@]}" undefine "$name" --nvram &>/dev/null || "${VIRSH[@]}" undefine "$name" >/dev/null
    fi
    for v in "$name.qcow2" "$name-seed.iso"; do
      "${VIRSH[@]}" vol-delete "$v" --pool "$POOL" &>/dev/null || true
    done
    rm -rf "$CACHE/seed-$name"
  done < <(nodes)
  if "${VIRSH[@]}" net-info "$NET_NAME" &>/dev/null; then
    log "removendo rede $NET_NAME"
    "${VIRSH[@]}" net-destroy "$NET_NAME" &>/dev/null || true
    "${VIRSH[@]}" net-undefine "$NET_NAME" >/dev/null
  fi
  rm -f "$INVENTORY" "$(dirname "$KEY")/known_hosts"   # chaves de host das VMs apagadas
  log "imagem base ($BASE_VOL) mantida no pool; para apagar: virsh vol-delete $BASE_VOL --pool $POOL"
}

cmd_status() {
  printf '%-14s %-10s %s\n' VM ESTADO IP
  while read -r name _ _ _ _ ip _; do
    printf '%-14s %-10s %s\n' "$name" "$("${VIRSH[@]}" domstate "$name" 2>/dev/null || echo ausente)" "$ip"
  done < <(nodes)
}

cmd_ssh() {
  local target=${1:?informe a VM, ex: desafio-cp1}; shift || true
  local ip; ip=$(nodes | awk -v n="$target" '$1==n {print $6}')
  [[ -n "$ip" ]] || die "VM '$target' não está em config.env"
  local cred; cred=$(cred_for "$ip")
  exec ssh -i "${cred#*:}" "${SSH_OPTS[@]/BatchMode=yes/BatchMode=no}" "${cred%%:*}@$ip" "$@"
}

case "${1:-}" in
  up) cmd_up ;;
  down) cmd_down ;;
  destroy) cmd_destroy ;;
  status) cmd_status ;;
  inventory) write_inventory ;;
  ssh) shift; cmd_ssh "$@" ;;
  *) echo "uso: $0 {up|down|destroy|status|inventory|ssh <vm> [cmd]}"; exit 1 ;;
esac

#!/bin/sh
# make verify-rollout: comportamento em mudança (checagens 8–11, D14). MEXE no cluster: reinicia pods,
# gira o token no cofre (e devolve o original no fim), tenta um deploy quebrado e cria um pod de teste.
# Usa o kubeconfig admin (D20) só para o que o deployer não pode: cofre, pod fora do namespace.
# O deploy quebrado (10) roda com o deployer, pelo contrato make deploy, como o pipeline rodaria.
#
#   variáveis: as do verify.sh + ADMIN_KUBECONFIG (padrão: bootstrap/.kube/admin.yaml),
#              IMAGE (padrão: o repositório da imagem em uso)
set -eu

root="$(cd "$(dirname "$0")/.." && pwd)"
deployer_kc="${KUBECONFIG:-$root/bootstrap/.kube/deployer.yaml}"
deployer_ctx="${KUBE_CONTEXT:-desafio-deployer}"
admin_kc="${ADMIN_KUBECONFIG:-$root/bootstrap/.kube/admin.yaml}"
svc="${SERVICE:-contador}"
ns="${NAMESPACE:-$svc}"
host="${HOST:-contador.exemplo.local}"
ips="${INGRESS_IPS:-192.168.150.21 192.168.150.22}"
ip="${ips%% *}"
pki="$root/bootstrap/.pki"

tmp="$(mktemp -d)"
load_pid=""
cleanup() {
  [ -z "$load_pid" ] || kill "$load_pid" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT

ka() { kubectl --kubeconfig "$admin_kc" --context desafio-admin "$@"; }
k() { ka -n "$ns" "$@"; }
pass() { printf '  ok    %s\n' "$*"; }
fail() { printf '  FAIL  %s\n' "$*" >&2; exit 1; }
step() { printf '\n[%s] %s\n' "$1" "$2"; }
https() { curl -sS --max-time 5 --cacert "$tmp/ca.crt" --resolve "$host:443:$ip" "$@"; }
visits() { https "https://$host/" | jq -r .visitas; }

k get secret "$svc-tls" -o jsonpath='{.data.ca\.crt}' | base64 -d > "$tmp/ca.crt"

# Carga contínua: uma requisição a cada 0,1 s, código HTTP de cada uma em $tmp/codes.
# Prova "sem erro durante o rollout" contando o que não foi 200 (000 = conexão recusada/timeout).
load_start() {
  : > "$tmp/codes"
  ( while :; do
      https -o /dev/null -w '%{http_code}\n' "https://$host/" >> "$tmp/codes" 2>/dev/null || echo 000 >> "$tmp/codes"
      sleep 0.1
    done ) &
  load_pid=$!
}
load_stop() {
  kill "$load_pid" 2>/dev/null || true; wait "$load_pid" 2>/dev/null || true; load_pid=""
  total="$(wc -l < "$tmp/codes")"; bad="$(grep -vc '^200$' "$tmp/codes" || true)"
  [ "$bad" = 0 ] || fail "$bad of $total requests failed during $1: $(grep -v '^200$' "$tmp/codes" | sort | uniq -c | tr '\n' ' ')"
  pass "$total requests during $1, 0 errors"
}
# Espera o Deployment passar de uma geração para a próxima e terminar o rollout.
wait_new_rollout() {
  i=0
  while [ "$(k get deploy "$svc" -o jsonpath='{.metadata.generation}')" = "$1" ]; do
    i=$((i + 1)); [ $i -lt 90 ] || fail "no new rollout after 90s ($2)"; sleep 1
  done
  k rollout status "deployment/$svc" --timeout 120s >/dev/null || fail "rollout did not finish ($2)"
  wait_old_pods_gone
}
# rollout status termina com os pods antigos ainda em Terminating: no preStop (5s) eles seguem atendendo
# (é o que evita erro no rollout). Para testar o comportamento NOVO, espera eles saírem de vez.
wait_old_pods_gone() {
  want="$(k get deploy "$svc" -o jsonpath='{.spec.replicas}')"
  i=0
  until [ "$(k get pods -l "app.kubernetes.io/instance=$svc" -o name | wc -l)" -eq "$want" ]; do
    i=$((i + 1)); [ $i -lt 60 ] || fail "old pods still terminating after 60s"; sleep 1
  done
}
# Grava o token no cofre (OpenBao dev) pelo stdin do exec: o valor não aparece em argumentos.
vault_put() {
  # shellcheck disable=SC2016 # $BAO_TOKEN e $v expandem no sh do pod, não aqui
  printf '%s\n%s\n' "$(cat "$pki/openbao-root.token")" "$1" | ka -n openbao exec -i openbao-0 -- sh -c \
    'read -r BAO_TOKEN && read -r v && export BAO_TOKEN && printf "%s" "$v" | bao kv put -mount=secret '"$svc"' api_token=- >/dev/null'
}
reset_code() { printf 'X-Api-Token: %s\n' "$1" > "$tmp/h"; https -o /dev/null -w '%{http_code}' -X POST -H @"$tmp/h" "https://$host/reset"; }
rotate_to() {
  gen="$(k get deploy "$svc" -o jsonpath='{.metadata.generation}')"
  vault_put "$1"
  # Sem esperar o refreshInterval (1h): pede ao ESO para sincronizar agora.
  k annotate externalsecret "$svc" --overwrite "force-sync=$(date +%s)" >/dev/null
  i=0
  until [ "$(k get secret "$svc-secrets" -o jsonpath='{.data.api_token}' | base64 -d)" = "$1" ]; do
    i=$((i + 1)); [ $i -lt 60 ] || fail "Secret not updated by the ESO after 60s"; sleep 1
  done
  wait_new_rollout "$gen" "Reloader after the Secret change"
}

step 8 "restart under load: zero errors, counter survives the new pods"
before="$(visits)"
old_pods="$(k get pods -l "app.kubernetes.io/instance=$svc" -o name | sort | tr '\n' ' ')"
load_start
k rollout restart "deployment/$svc" >/dev/null
k rollout status "deployment/$svc" --timeout 180s >/dev/null || fail "restart did not finish"
wait_old_pods_gone   # a carga cobre até o último pod antigo sair
load_stop "the rolling restart (maxSurge 1, maxUnavailable 0, preStop 5s)"
new_pods="$(k get pods -l "app.kubernetes.io/instance=$svc" --field-selector=status.phase=Running -o name | sort | tr '\n' ' ')"
[ "$old_pods" != "$new_pods" ] || fail "pods were not replaced"
after="$(visits)"
[ "$after" -gt "$before" ] || fail "counter went back ($before → $after): volume not persisted"
pass "all pods replaced; visits $before → $after (persistent volume)"

step 9 "token rotation: vault → External Secrets → Reloader → rollout"
original="$(cat "$pki/contador-api.token")"
new="rotated-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
load_start
rotate_to "$new"
load_stop "the rotation rollout"
[ "$(reset_code "$original")" = 401 ] || fail "old token still accepted"
[ "$(reset_code "$new")" = 200 ] || fail "new token rejected"
pass "after rotation: old token 401, new token 200 (no manual step, no image change)"
rotate_to "$original"
[ "$(reset_code "$original")" = 200 ] || fail "original token not restored"
pass "original token restored (same flow)"

step 10 "broken deploy: helm rolls back, the old version keeps serving"
image="$(k get deploy "$svc" -o jsonpath='{.spec.template.spec.containers[0].image}')"
rev="$(k get deploy "$svc" -o jsonpath='{.metadata.annotations.deployment\.kubernetes\.io/revision}')"
load_start
if KUBECONFIG="$deployer_kc" KUBE_CONTEXT="$deployer_ctx" IMAGE="${IMAGE:-${image%:*}}" ROLLOUT_TIMEOUT=60s \
   "$root/scripts/deploy.sh" producao does-not-exist > "$tmp/deploy.log" 2>&1; then
  fail "deploy of a nonexistent tag succeeded"
fi
k rollout status "deployment/$svc" --timeout 120s >/dev/null || fail "Deployment not healthy after the rollback"
wait_old_pods_gone
load_stop "the failed deploy and the rollback"
pass "make deploy failed (job would be red): $(grep -m1 -iE 'context deadline|timed out|failed' "$tmp/deploy.log" | cut -c1-110)"
[ "$(k get deploy "$svc" -o jsonpath='{.spec.template.spec.containers[0].image}')" = "$image" ] || fail "image not restored"
pass "image back to $image (Deployment revision $rev → $(k get deploy "$svc" -o jsonpath='{.metadata.annotations.deployment\.kubernetes\.io/revision}'))"
pass "helm history: $(helm --kubeconfig "$deployer_kc" --kube-context "$deployer_ctx" -n "$ns" history "$svc" --max 3 -o json \
  | jq -r 'map("\(.revision) \(.status) \(.description | .[0:40])") | join(" | ")')"

step 11 "NetworkPolicy: only the Ingress controller reaches the app"
url="http://$svc.$ns.svc:8080/healthz"
if ka -n default run "np-test-$$" --image=busybox:1.37 --restart=Never --rm -i --quiet \
     --pod-running-timeout=90s -- wget -T 3 -qO- "$url" > "$tmp/np.log" 2>&1; then
  fail "a pod in namespace default reached $url"
fi
# kube-router rejeita (REJECT → "connection refused") em vez de descartar. Para "refused" não ser só
# "Service sem pod", confere que o Service tem endpoints prontos.
grep -qiE 'connection refused|timed out' "$tmp/np.log" || fail "test pod failed for another reason: $(tr '\n' ' ' < "$tmp/np.log")"
ready="$(k get endpointslices -l "kubernetes.io/service-name=$svc" -o json | jq '[.items[].endpoints[] | select(.conditions.ready)] | length')"
[ "$ready" -ge 1 ] || fail "Service $svc has no ready endpoints: the block test proves nothing"
pass "pod in namespace default → $url: $(grep -oiE 'connection refused|timed out' "$tmp/np.log" | head -1) (blocked, $ready ready endpoints behind the Service)"
pass "Traefik → app: 200 (checks 2 and 8)"

printf '\nverify-rollout: all checks passed\n'

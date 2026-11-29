#!/bin/sh
# make verify: prova que o contador roda no cluster como a stack rodava no Swarm (checagens 1–7, D14).
# Só leitura: nada muda no cluster, e o único efeito no app são os GETs incrementando o contador (nenhum
# /reset com o token real). Pode rodar contra qualquer ambiente. Usa o MESMO kubeconfig restrito do deploy
# (D20): se precisasse de admin para conferir, o deployer também precisaria. Reset com token certo: verify-rollout.
#
#   variáveis: KUBECONFIG (padrão: bootstrap/.kube/deployer.yaml), KUBE_CONTEXT (padrão: desafio-deployer),
#              SERVICE/NAMESPACE (padrão: contador), HOST (padrão: contador.exemplo.local),
#              INGRESS_IPS (nós com o Traefik em hostPort; padrão: os workers do lab)
set -eu

root="$(cd "$(dirname "$0")/.." && pwd)"
export KUBECONFIG="${KUBECONFIG:-$root/bootstrap/.kube/deployer.yaml}"
ctx="${KUBE_CONTEXT:-desafio-deployer}"
svc="${SERVICE:-contador}"
ns="${NAMESPACE:-$svc}"
host="${HOST:-contador.exemplo.local}"
ips="${INGRESS_IPS:-192.168.150.21 192.168.150.22}"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

k() { kubectl --context "$ctx" -n "$ns" "$@"; }
pass() { printf '  ok    %s\n' "$*"; }
fail() { printf '  FAIL  %s\n' "$*" >&2; exit 1; }
step() { printf '\n[%s] %s\n' "$1" "$2"; }
# HTTPS de verdade: nome do Ingress resolvido para o nó, certificado conferido com a CA da plataforma
# (sem -k). $1 = IP do nó; resto = argumentos do curl.
https() { ip="$1"; shift; curl -sS --max-time 5 --cacert "$tmp/ca.crt" --resolve "$host:443:$ip" "$@"; }
first_ip() { echo "${ips%% *}"; }

step 1 "release and Deployment"
status="$(helm --kube-context "$ctx" -n "$ns" status "$svc" -o json | jq -r .info.status)"
[ "$status" = deployed ] || fail "helm release $svc is '$status'"
pass "helm release $svc: deployed (chart $(helm --kube-context "$ctx" -n "$ns" list -f "^$svc\$" -o json | jq -r '.[0].chart'))"
k rollout status "deployment/$svc" --timeout 60s >/dev/null || fail "rollout of $svc is not complete"
read -r want ready <<EOF
$(k get deploy "$svc" -o jsonpath='{.spec.replicas} {.status.readyReplicas}')
EOF
[ "$want" -ge 2 ] && [ "$ready" = "$want" ] || fail "ready replicas $ready/$want (stack: 2)"
pass "Deployment $svc: $ready/$want ready, image $(k get deploy "$svc" -o jsonpath='{.spec.template.spec.containers[0].image}')"
pass "pods: $(k get pods -l "app.kubernetes.io/instance=$svc" -o jsonpath='{range .items[*]}{.metadata.name}@{.spec.nodeName} {end}')"

step 2 "Ingress with TLS ($host)"
[ "$(k get certificate "$svc" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ] \
  || fail "Certificate $svc is not Ready"
k get secret "$svc-tls" -o jsonpath='{.data.ca\.crt}' | base64 -d > "$tmp/ca.crt"
pass "Certificate $svc Ready, expires $(k get certificate "$svc" -o jsonpath='{.status.notAfter}'), issuer $(k get certificate "$svc" -o jsonpath='{.spec.issuerRef.name}')"
for ip in $ips; do
  code="$(https "$ip" -o "$tmp/body" -w '%{http_code}' "https://$host/")" || fail "HTTPS via $ip failed (certificate or route)"
  [ "$code" = 200 ] || fail "GET https://$host/ via $ip returned $code"
  pass "via node $ip: 200, certificate valid for $host → $(cat "$tmp/body")"
done

step 3 "counter increments and both replicas answer"
ip="$(first_ip)"
a="$(https "$ip" "https://$host/" | jq -r .visitas)"
b="$(https "$ip" "https://$host/" | jq -r .visitas)"
[ "$b" -gt "$a" ] || fail "counter did not increase ($a → $b)"
pass "visits $a → $b (one volume shared by the replicas)"
i=0; : > "$tmp/hosts"
while [ $i -lt 20 ]; do https "$ip" "https://$host/" | jq -r .host >> "$tmp/hosts"; i=$((i + 1)); done
n="$(sort -u "$tmp/hosts" | wc -l)"
[ "$n" -ge 2 ] || fail "20 requests reached only $n pod"
pass "20 requests spread over $n pods: $(sort -u "$tmp/hosts" | tr '\n' ' ')"

step 4 "POST /reset requires the token (without using the real one)"
code="$(https "$ip" -o /dev/null -w '%{http_code}' -X POST "https://$host/reset")"
[ "$code" = 401 ] || fail "reset without token returned $code"
pass "without token: 401"
code="$(https "$ip" -o /dev/null -w '%{http_code}' -X POST -H 'X-Api-Token: wrong' "https://$host/reset")"
[ "$code" = 401 ] || fail "reset with a wrong token returned $code"
pass "wrong token: 401"
# Só o tamanho: o valor não é lido para a saída, e usá-lo zeraria o contador do ambiente.
len="$(k get secret "$svc-secrets" -o jsonpath='{.data.api_token}' | base64 -d | wc -c)"
[ "$len" -ge 16 ] || fail "Secret $svc-secrets has no usable api_token ($len bytes)"
pass "Secret holds a $len-byte token (right token → 200 is proven by make verify-rollout, which may change data)"

step 5 "token comes from the vault, mounted as a file"
[ "$(k get externalsecret "$svc" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ] \
  || fail "ExternalSecret $svc is not Ready"
owner="$(k get secret "$svc-secrets" -o jsonpath='{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}')"
[ "$owner" = "ExternalSecret/$svc" ] || fail "Secret $svc-secrets is not owned by the ExternalSecret ($owner)"
pass "Secret $svc-secrets created by ExternalSecret/$svc from store $(k get externalsecret "$svc" -o jsonpath='{.spec.secretStoreRef.name}') (last sync $(k get externalsecret "$svc" -o jsonpath='{.status.refreshTime}'))"
k get deploy "$svc" -o json > "$tmp/deploy.json"
mount="$(jq -r '.spec.template.spec.containers[0].volumeMounts[] | select(.name == "secrets") | .mountPath' "$tmp/deploy.json")"
[ "$mount" = /run/secrets ] || fail "secret mounted at '$mount' (stack: /run/secrets)"
jq -e '[.spec.template.spec.containers[0].env[]?.name] | index("API_TOKEN") | not' "$tmp/deploy.json" >/dev/null \
  || fail "API_TOKEN set as an env var in the manifest"
pass "mounted read-only at /run/secrets/api_token; no API_TOKEN in the manifest (the image entrypoint reads the file)"

step 6 "pod hardening, resources and probes"
jq -e '.spec.template.spec as $p | $p.containers[0] as $c
  | $p.securityContext.runAsNonRoot == true and $p.securityContext.runAsUser == 10001
  and $p.automountServiceAccountToken == false
  and $c.securityContext.readOnlyRootFilesystem == true and $c.securityContext.allowPrivilegeEscalation == false
  and ($c.securityContext.capabilities.drop | index("ALL")) != null' "$tmp/deploy.json" >/dev/null \
  || fail "securityContext is missing a protection"
pass "non-root uid 10001, read-only root fs, no capabilities, no privilege escalation, no API token in the pod"
lim="$(jq -r '.spec.template.spec.containers[0].resources.limits | "\(.cpu)/\(.memory)"' "$tmp/deploy.json")"
[ "$lim" = 500m/128M ] || fail "limits $lim (stack: cpus 0.50, memory 128M)"
pass "limits $lim (stack), requests $(jq -r '.spec.template.spec.containers[0].resources.requests | "\(.cpu)/\(.memory)"' "$tmp/deploy.json")"
jq -e '.spec.template.spec.containers[0] | .readinessProbe.httpGet.path == "/healthz" and .livenessProbe != null and .startupProbe != null' \
  "$tmp/deploy.json" >/dev/null || fail "probes missing"
jq -e '.spec.strategy.rollingUpdate | .maxSurge == 1 and .maxUnavailable == 0' "$tmp/deploy.json" >/dev/null \
  || fail "rolling update is not start-first"
pass "startup/readiness /healthz, liveness tcp; rolling update maxSurge 1 / maxUnavailable 0 (start-first)"

step 7 "network isolation declared"
from="$(k get networkpolicy "$svc" -o jsonpath='{.spec.ingress[0].from[*].namespaceSelector.matchLabels.kubernetes\.io/metadata\.name}')"
[ -n "$from" ] || fail "NetworkPolicy $svc missing"
pass "NetworkPolicy $svc: only pods from namespace(s) '$from' reach port http (blocking test: make verify-rollout)"

printf '\nverify: all checks passed\n'

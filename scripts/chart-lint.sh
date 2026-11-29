#!/bin/sh
# make chart-lint: o chart genérico contra TODOS os serviços e ambientes, sem cluster.
#   helm lint + values.schema.json  → chave errada ou obrigatória faltando
#   helm template | kubeconform     → manifest inválido para o Kubernetes (e CRDs) da versão do cluster
#   charts/service/ci/*-values.yaml → serviços fictícios com o que nenhum real usa (válvulas de escape)
#   clusters/*.yaml                 → id, ambiente, labels de observabilidade e serviços existentes
#   argocd/                         → exemplos do ArgoCD também validados
# Com centenas de serviços, é aqui que um values quebrado aparece, no PR, antes de qualquer deploy.
set -eu

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
k8s_version="${K8S_VERSION:-1.36.0}"   # o k0s do cluster (ansible/inventory)
# Schemas dos CRDs (cert-manager, External Secrets, ArgoCD) num commit fixo do catálogo.
crds="https://raw.githubusercontent.com/datreeio/CRDs-catalog/b50f3fbc45169a14b6d2d3f767b32fd96ef4a3fa/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
kubeconform_() { kubeconform -strict -summary -kubernetes-version "$k8s_version" -schema-location default -schema-location "$crds" "$@"; }

n=0
for dir in services/*/*/; do
  dir="${dir%/}"; svc="$(basename "$(dirname "$dir")")"; env="$(basename "$dir")"
  echo "== $svc/$env"
  set -- -f "services/$svc/values.yaml" -f "$dir/values.yaml" --set-string image.tag=0.0.0-lint
  helm lint --quiet --strict charts/service "$@"
  helm template "$svc" charts/service --namespace "$svc" "$@" | kubeconform_ -
  n=$((n + 1))
done
[ "$n" -gt 0 ] || { echo "error: no services/<svc>/<environment>/ found" >&2; exit 1; }

# Serviços fictícios que exercitam o que nenhum serviço real usa ainda (válvulas de escape, R4).
for f in charts/service/ci/*-values.yaml; do
  echo "== $f"
  helm lint --quiet --strict charts/service -f "$f"
  helm template ci charts/service --namespace ci -f "$f" | kubeconform_ -
done

# clusters/*.yaml (R5): o que o ApplicationSet lê. Erro aqui seria uma Application quebrada só no ArgoCD.
for f in clusters/*.yaml; do
  [ -e "$f" ] || continue
  echo "== $f"
  id="$(yq -r '.cluster.id // ""' "$f")"; env="$(yq -r '.cluster.environment // ""' "$f")"
  [ "$id" = "$(basename "$f" .yaml)" ] || { echo "error: $f: cluster.id '$id' must match the file name" >&2; exit 1; }
  echo "$id" | grep -Eq '^[a-z0-9]+(-[a-z0-9]+)+$' || { echo "error: $f: cluster.id '$id' is not <org>-<env>-<region>-<seq>" >&2; exit 1; }
  [ -n "$(yq -r '.cluster.region // ""' "$f")" ] || { echo "error: $f: cluster.region missing" >&2; exit 1; }
  # Os labels de observabilidade são o que alerta e dashboard agrupam: não podem divergir do cluster.
  [ "$(yq -r '.observability.labels.cluster' "$f")" = "$id" ] && [ "$(yq -r '.observability.labels.environment' "$f")" = "$env" ] \
    || { echo "error: $f: observability.labels must repeat cluster.id and cluster.environment" >&2; exit 1; }
  for s in $(yq -r '.services[] | .name + "=" + .chart' "$f"); do
    name="${s%%=*}"; chart="${s#*=}"
    [ -f "services/$name/$env/values.yaml" ] || { echo "error: $f: services/$name/$env/values.yaml not found" >&2; exit 1; }
    echo "$chart" | grep -Eq '^chart-v[0-9]+\.[0-9]+\.[0-9]+$' || { echo "error: $f: $name chart '$chart' is not chart-vX.Y.Z" >&2; exit 1; }
    echo "   $name ($env) chart $chart"
  done
done

echo "== argocd/"
kubeconform_ argocd/
echo "chart-lint: $n service×environment folder(s) ok"

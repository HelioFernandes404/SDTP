#!/bin/sh
# make chart-lint: o chart genérico contra TODOS os serviços e ambientes, sem cluster.
#   helm lint + values.schema.json  → chave errada ou obrigatória faltando
#   helm template | kubeconform     → manifest inválido para o Kubernetes (e CRDs) da versão do cluster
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

echo "== argocd/"
kubeconform_ argocd/
echo "chart-lint: $n service×environment folder(s) ok"

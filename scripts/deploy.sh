#!/bin/sh
# Contrato de deploy do pipeline: o job só chama este script com o ambiente e a tag da imagem.
# Parte 3: helm upgrade do chart genérico (charts/service) com os values do serviço e do ambiente.
# Chart, values e imagem vêm do MESMO commit (o checkout do pipeline). Com GitOps (README), só o corpo
# deste script muda: em vez de helm, grava a tag no repo de estado.
#
#   uso: scripts/deploy.sh <homologacao|producao> <tag-da-imagem>
#   variáveis: IMAGE (repositório da imagem), KUBE_CONTEXT (contexto do kubeconfig do ambiente),
#              SERVICE (padrão: contador), NAMESPACE (padrão: o nome do serviço), ROLLOUT_TIMEOUT (padrão: 3m)
set -eu

ambiente="${1:?uso: deploy.sh <ambiente> <tag>}"
tag="${2:?uso: deploy.sh <ambiente> <tag>}"
: "${IMAGE:?defina IMAGE (ex.: ghcr.io/org/contador)}"
: "${KUBE_CONTEXT:?defina KUBE_CONTEXT (contexto do cluster de $ambiente)}"
svc="${SERVICE:-contador}"
ns="${NAMESPACE:-$svc}"

raiz="$(cd "$(dirname "$0")/.." && pwd)"
base="$raiz/services/$svc/values.yaml"
amb="$raiz/services/$svc/$ambiente/values.yaml"
for f in "$base" "$amb"; do
  [ -f "$f" ] || { echo "erro: $f não existe (serviço '$svc' sem o ambiente '$ambiente'?)" >&2; exit 1; }
done

echo "deploy: $svc em $ambiente <- $IMAGE:$tag (contexto $KUBE_CONTEXT, namespace $ns)"
# --set-string: tag "1.10" com --set viraria o número 1.1.
# --rollback-on-failure (implica --wait=watcher): pods novos não ficam prontos no timeout = volta
#   imagem + config para a última release boa (o failure_action: rollback do Swarm) e o job fica vermelho.
# Sem --create-namespace: o namespace (com quota) é da plataforma; o deployer nem tem permissão para criar.
if ! helm upgrade --install "$svc" "$raiz/charts/service" \
  --kube-context "$KUBE_CONTEXT" --namespace "$ns" \
  -f "$base" -f "$amb" \
  --set-string image.repository="$IMAGE" --set-string image.tag="$tag" \
  --rollback-on-failure --timeout "${ROLLOUT_TIMEOUT:-3m}" \
  --history-max 10 --description "$ambiente $tag (pipeline)"; then
  echo "erro: deploy de $tag em $ambiente falhou; o helm voltou para a última release boa." >&2
  echo "      histórico: helm --kube-context $KUBE_CONTEXT -n $ns history $svc" >&2
  exit 1
fi

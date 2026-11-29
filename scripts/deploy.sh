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

# Migração única (R3): um Deployment criado fora do Helm (ex.: o kubectl da Parte 2) faria o helm parar
# com "cannot be imported". Adotar recurso de outro dono é decisão humana, uma vez por ambiente.
existe="$(kubectl --context "$KUBE_CONTEXT" -n "$ns" get deployment "$svc" --ignore-not-found \
  -o jsonpath='{.metadata.name}|{.metadata.labels.app\.kubernetes\.io/managed-by}')"
if [ -n "$existe" ] && [ "${existe#*|}" != Helm ]; then
  cat >&2 <<FIM
erro: deployment/$svc já existe em $ns e não é do Helm (managed-by='${existe#*|}'). Migração única, escolha uma:
  1) adotar, se o selector atual for app.kubernetes.io/name=$svc,app.kubernetes.io/instance=$svc:
       o mesmo helm upgrade deste script com --take-ownership, uma vez
  2) selector diferente (é imutável): apagar e deixar o helm recriar (fora do ar até os pods novos subirem):
       kubectl --context $KUBE_CONTEXT -n $ns delete deployment $svc
FIM
  exit 1
fi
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
  # Não dá para afirmar "voltou": erro de schema ou de acesso falha antes de mudar qualquer coisa, e
  # numa primeira instalação o --rollback-on-failure desinstala. O histórico diz o que aconteceu.
  echo "erro: deploy de $tag em $ambiente falhou (pods novos não ficaram prontos, values inválidos ou sem acesso)." >&2
  echo "      se chegou a aplicar, o helm voltou para a última release boa; confira:" >&2
  echo "      helm --kube-context $KUBE_CONTEXT -n $ns history $svc" >&2
  exit 1
fi

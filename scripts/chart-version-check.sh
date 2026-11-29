#!/bin/sh
# CI (D17): mudou algo em charts/service/ → a version do Chart.yaml tem que subir. Sem isso, duas versões
# diferentes do chart teriam o mesmo número, e fixar "chart-v0.1.0" num serviço não garantiria nada.
#   uso: scripts/chart-version-check.sh <ref-base>   (ex.: origin/develop)
set -eu

base="${1:?usage: chart-version-check.sh <base-ref>}"
chart=charts/service
# version do Chart.yaml sem aspas; vazio se não for SemVer X.Y.Z(-pre)
chart_version() {
  sed -n 's/^version:[[:space:]]*//p' "$@" | sed 's/[[:space:]]*#.*//; s/^["'"'"']//; s/["'"'"']$//' \
    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$' || true
}

# Ref que não resolve (nome errado, fetch que não criou origin/<branch>) NÃO é "chart novo".
git rev-parse --verify -q "$base^{commit}" >/dev/null || { echo "error: base ref '$base' not found" >&2; exit 1; }

if ! git cat-file -e "$base:$chart/Chart.yaml" 2>/dev/null; then
  echo "new chart (not in $base): ok"
  exit 0
fi
if git diff --quiet "$base"...HEAD -- "$chart"; then
  echo "$chart unchanged since $base: ok"
  exit 0
fi
old="$(git show "$base:$chart/Chart.yaml" | chart_version)"
new="$(chart_version "$chart/Chart.yaml")"
[ -n "$new" ] || { echo "error: $chart/Chart.yaml version is not SemVer X.Y.Z" >&2; exit 1; }
if [ "$old" = "$new" ]; then
  echo "error: $chart changed since $base but version is still $new; bump version in Chart.yaml (SemVer)" >&2
  git diff --stat "$base"...HEAD -- "$chart" >&2
  exit 1
fi
# A maior das duas tem que ser a nova (sort -V entende SemVer simples).
[ "$(printf '%s\n%s\n' "$old" "$new" | sort -V | tail -1)" = "$new" ] || {
  echo "error: version went down ($old → $new)" >&2; exit 1; }
echo "chart: $old → $new ok"

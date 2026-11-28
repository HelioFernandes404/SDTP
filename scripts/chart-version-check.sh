#!/bin/sh
# CI (D17): mudou algo em charts/service/ → a version do Chart.yaml tem que subir. Sem isso, duas versões
# diferentes do chart teriam o mesmo número, e fixar "chart-v0.1.0" num serviço não garantiria nada.
#   uso: scripts/chart-version-check.sh <ref-base>   (ex.: origin/develop)
set -eu

base="${1:?usage: chart-version-check.sh <base-ref>}"
chart=charts/service

if ! git cat-file -e "$base:$chart/Chart.yaml" 2>/dev/null; then
  echo "new chart (not in $base): ok"
  exit 0
fi
if git diff --quiet "$base"...HEAD -- "$chart"; then
  echo "$chart unchanged since $base: ok"
  exit 0
fi
version() { sed -n 's/^version:[[:space:]]*\([^[:space:]#]*\).*/\1/p'; }
old="$(git show "$base:$chart/Chart.yaml" | version)"
new="$(version < "$chart/Chart.yaml")"
if [ "$old" = "$new" ]; then
  echo "error: $chart changed since $base but version is still $new; bump version in Chart.yaml (SemVer)" >&2
  git diff --stat "$base"...HEAD -- "$chart" >&2
  exit 1
fi
# A maior das duas tem que ser a nova (sort -V entende SemVer simples).
[ "$(printf '%s\n%s\n' "$old" "$new" | sort -V | tail -1)" = "$new" ] || {
  echo "error: version went down ($old → $new)" >&2; exit 1; }
echo "chart: $old → $new ok"

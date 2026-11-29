#!/bin/sh
# make chart-release: cria e envia a tag chart-vX.Y.Z com a version do charts/service/Chart.yaml (D17).
# É a tag que o ArgoCD fixa (argocd/applicationset.yaml). Ciclo separado da release do app (make release).
set -eu

branch="$(git rev-parse --abbrev-ref HEAD)"
[ "$branch" = develop ] || { echo "error: chart-release runs from develop (you are on '$branch')" >&2; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "error: local changes or untracked files" >&2; exit 1; }

git fetch --quiet --tags origin develop
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/develop)" ] || {
  echo "error: HEAD differs from origin/develop; the tag must point to a commit on origin" >&2; exit 1; }

# version do Chart.yaml sem aspas; vazio se não for SemVer X.Y.Z(-pre)
chart_version() {
  sed -n 's/^version:[[:space:]]*//p' "$@" | sed 's/[[:space:]]*#.*//; s/^["'"'"']//; s/["'"'"']$//' \
    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$' || true
}
version="$(chart_version charts/service/Chart.yaml)"
[ -n "$version" ] || { echo "error: charts/service/Chart.yaml version is not SemVer X.Y.Z" >&2; exit 1; }
tag="chart-v$version"
if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
  echo "error: $tag already exists ($(git rev-list -n1 "$tag" | cut -c1-7)); bump version in Chart.yaml" >&2
  exit 1
fi

echo "commit: $(git log -1 --format='%h %s')"
printf 'Create and push tag %s? [y/N] ' "$tag"
read -r answer
[ "$answer" = y ] || { echo "cancelled"; exit 1; }

git tag -a "$tag" -m "chart service $version"
git push origin "$tag" || { git tag -d "$tag" >/dev/null; echo "error: tag push failed; local tag removed" >&2; exit 1; }

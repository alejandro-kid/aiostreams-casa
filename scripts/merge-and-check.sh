#!/usr/bin/env bash
# Clona la rama de casa, combina una etiqueta oficial SIN subir nada y comprueba que el resultado
# sirve para la imagen fina. Uso: merge-and-check.sh <etiqueta> <directorio>
# Salida: 0 bien · 3 conflicto (ficheros en <directorio>.conflicts) · 4 difiere en dependencias.
set -euo pipefail

TAG=${1:?falta la etiqueta, p. ej. v2.39.3}
DIR=${2:?falta el directorio de trabajo}
CASA_REPO=${CASA_REPO:-https://github.com/alejandro-kid/AIOStreams.git}
CASA_REF=${CASA_REF:-casa}
UPSTREAM_REPO=${UPSTREAM_REPO:-https://github.com/Viren070/AIOStreams.git}
# Lo que la imagen oficial trae de SU etiqueta y la imagen fina no sustituye.
PINNED=(pnpm-lock.yaml pnpm-workspace.yaml package.json 'packages/*/package.json' patches
  resources scripts packages/server/src/static Dockerfile)

rm -rf "$DIR" "$DIR.conflicts"
git clone --quiet "$CASA_REPO" "$DIR"
cd "$DIR"
git checkout --quiet --detach "$(git rev-parse --verify --quiet "origin/$CASA_REF" || echo "$CASA_REF")"
git fetch --quiet "$UPSTREAM_REPO" "refs/tags/$TAG:refs/tags/$TAG"

if ! git -c user.name=casa -c user.email=casa@localhost merge --quiet --no-edit "$TAG" >&2; then
  git diff --name-only --diff-filter=U >"$DIR.conflicts"
  echo "Conflicto al combinar $TAG en $CASA_REF:" >&2
  sed 's/^/  /' "$DIR.conflicts" >&2
  exit 3
fi

if ! git diff --quiet "$TAG" HEAD -- "${PINNED[@]}"; then
  echo "La rama difiere de $TAG en dependencias o ficheros que la imagen copia aparte:" >&2
  git diff --stat "$TAG" HEAD -- "${PINNED[@]}" >&2
  exit 4
fi

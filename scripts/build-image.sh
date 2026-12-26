#!/usr/bin/env bash
# Construye la imagen fina a partir de un árbol ya compilado.
# Uso: build-image.sh <etiqueta> <directorio> <nombre> [--push]
#   sin --push: carga en local la variante de esta máquina (para la prueba de humo)
#   con --push: publica arm64 + amd64 y deja el digest en <directorio>.digest
set -euo pipefail

TAG=${1:?falta la etiqueta}
DIR=${2:?falta el directorio del árbol compilado}
NAME=${3:?falta el nombre de la imagen}
MODE=${4:-}
BASE_IMAGE=${BASE_IMAGE:-ghcr.io/viren070/aiostreams}
HERE=$(cd "$(dirname "$0")/.." && pwd)

ctx=$(mktemp -d)
trap 'rm -rf "$ctx"' EXIT
for pkg in core server frontend web; do
  [ -d "$DIR/packages/$pkg/dist" ] || { echo "Falta packages/$pkg/dist: compila antes" >&2; exit 1; }
  cp -R "$DIR/packages/$pkg/dist" "$ctx/$pkg-dist"
done
cp "$HERE/Dockerfile" "$ctx/Dockerfile"

if [ "$MODE" = --push ]; then
  docker buildx build --platform linux/arm64,linux/amd64 --provenance=false \
    --build-arg BASE="$BASE_IMAGE:$TAG" -t "$NAME" --push --metadata-file "$ctx/meta.json" "$ctx"
  jq -er '."containerimage.digest"' "$ctx/meta.json" >"$DIR.digest"
else
  docker buildx build --provenance=false --build-arg BASE="$BASE_IMAGE:$TAG" -t "$NAME" --load "$ctx"
fi

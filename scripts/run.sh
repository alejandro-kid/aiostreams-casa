#!/usr/bin/env bash
# El constructor entero, en dos fases para que las credenciales de publicar solo existan en la segunda.
#   run.sh prepare   elige versión, combina, compila, pasa los tests, construye y pasa la prueba de humo
#   run.sh publish   publica la imagen ya probada y la apunta en versions.log
# Funciona igual en GitHub Actions y en el portátil (vía de emergencia).
# Entorno: STABLE_TAG (forzar etiqueta), IMAGE_REPO, WORK, y los de los scripts que llama.
set -euo pipefail

HERE=$(cd "$(dirname "$0")/.." && pwd)
WORK=${WORK:-$HERE/work}
IMAGE_REPO=${IMAGE_REPO:-ghcr.io/alejandro-kid/aiostreams-casa}
CASA_REPO=${CASA_REPO:-https://github.com/alejandro-kid/AIOStreams.git}
CASA_REF=${CASA_REF:-casa}
export CASA_REPO CASA_REF
TREE=$WORK/tree
VARS=$WORK/vars

stage() { # nombre de la etapa en curso, para explicar un fallo
  echo "$1" >"$WORK/stage"
  echo "== $1"
}
out() { # clave=valor para pasos posteriores del flujo
  [ -z "${GITHUB_OUTPUT:-}" ] || echo "$1" >>"$GITHUB_OUTPUT"
}

prepare() {
  rm -rf "$WORK"
  mkdir -p "$WORK"

  stage "elegir versión"
  local tag=${STABLE_TAG:-} sha name previous
  [ -n "$tag" ] || tag=$("$HERE/scripts/pick-version.sh")
  if [ -z "$tag" ]; then
    echo "No hay versión estable que construir todavía."
    out ready=false
    return 0
  fi
  [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Etiqueta no válida: $tag" >&2; exit 2; }
  sha=$(git ls-remote "$CASA_REPO" "refs/heads/$CASA_REF" | cut -c1-9)
  [ -n "$sha" ] || sha=$(git -C "$CASA_REPO" rev-parse --short=9 "$CASA_REF")
  name=$IMAGE_REPO:$tag-$sha
  # Solo cuenta la última línea: es la que lee el instalador.
  if [[ "$(awk '!/^#/ && NF {ref = $4} END {print ref}' "$HERE/versions.log")" == "$name@"* ]]; then
    echo "$name ya es la última publicada."
    out ready=false
    return 0
  fi
  printf 'TAG=%s\nSHA=%s\nNAME=%s\n' "$tag" "$sha" "$name" >"$VARS"
  out "tag=$tag"

  stage "combinar $tag en $CASA_REF"
  "$HERE/scripts/merge-and-check.sh" "$tag" "$TREE"

  stage "compilar"
  (cd "$TREE" && pnpm install --frozen-lockfile && pnpm run build)

  stage "tests"
  (cd "$TREE/packages/core" &&
    timeout 900 npx tsx --test --import ./test/setup.ts "src/**/*.test.ts")
  (cd "$TREE" && timeout 600 pnpm -F server test)

  stage "construir la imagen"
  "$HERE/scripts/build-image.sh" "$tag" "$TREE" "$name"

  stage "prueba de humo"
  previous=$(awk '!/^#/ && NF {ref = $4} END {print ref}' "$HERE/versions.log")
  "$HERE/scripts/smoke.sh" "$name" "${tag#v}" "${PREVIOUS:-$previous}"

  out ready=true
  out "name=$name"
  echo "Lista para publicar: $name"
}

publish() {
  # `vars` viene del trabajo que ejecuta código ajeno: se lee como datos, nunca se ejecuta.
  local TAG SHA NAME
  TAG=$(sed -n 's/^TAG=//p' "$VARS")
  SHA=$(sed -n 's/^SHA=//p' "$VARS")
  [[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && "$SHA" =~ ^[0-9a-f]{9}$ ]] ||
    { echo "vars no es válido" >&2; exit 2; }
  NAME=$IMAGE_REPO:$TAG-$SHA
  if [[ "$(awk '!/^#/ && NF {ref = $4} END {print ref}' "$HERE/versions.log")" == "$NAME@"* ]]; then
    echo "$NAME ya es la última publicada."
    out published=false
    return 0
  fi
  stage "publicar"
  "$HERE/scripts/build-image.sh" "$TAG" "$TREE" "$NAME" --push
  printf '%s %s %s %s@%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$TAG" "$SHA" "$NAME" \
    "$(cat "$TREE.digest")" >>"$HERE/versions.log"
  tail -n 1 "$HERE/versions.log"
  out published=true
}

case ${1:-} in
  prepare) prepare ;;
  publish) publish ;;
  *) echo "Uso: run.sh prepare|publish" >&2; exit 2 ;;
esac

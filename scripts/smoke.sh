#!/usr/bin/env bash
# Prueba de humo de una imagen de casa. Uso: smoke.sh <imagen> <versión> [<imagen-anterior>]
#   1. arranca con datos vacíos y responde como <versión>;
#   2. con Real-Debrid (clave falsa) y la opción activada, el manifiesto declara `subtitles` y la
#      ruta de subtítulos responde con una lista; sin la opción, no los declara;
#   3. si se da <imagen-anterior>: arranca esa sobre un volumen, crea una configuración, y la imagen
#      nueva arranca sobre el mismo volumen, conserva la configuración y vuelve a pasar 1 y 2.
set -euo pipefail

IMAGE=${1:?falta la imagen}
VERSION=${2:?falta la versión esperada, p. ej. 2.39.3}
PREVIOUS=${3:-}
PORT=${SMOKE_PORT:-3000}
START_WAIT_S=${START_WAIT_S:-240}
NAME=casa-smoke-$$
VOLUME=casa-smoke-$$
URL=http://127.0.0.1:$PORT
SECRET=$(openssl rand -hex 32)

cleanup() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker volume rm "$VOLUME" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() {
  echo "HUMO: FALLO — $*" >&2
  docker logs --tail 40 "$NAME" >&2 2>&1 || true
  exit 1
}

start() { # imagen
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" -p "127.0.0.1:$PORT:3000" -v "$VOLUME:/app/data" \
    -e SECRET_KEY="$SECRET" -e BASE_URL="$URL" "$1" >/dev/null
}

wait_version() { # versión esperada, o vacío para aceptar cualquiera
  local got='' deadline=$((SECONDS + START_WAIT_S))
  while [ $SECONDS -lt $deadline ]; do
    got=$(curl -fsS -m 5 "$URL/api/v1/status" 2>/dev/null | jq -r '.data.version' 2>/dev/null) || got=''
    if [ -n "$got" ]; then
      [ -z "$1" ] || [ "$got" = "$1" ] || fail "responde como $got y se esperaba $1"
      return 0
    fi
    [ "$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" = true ] ||
      fail "el contenedor se paró al arrancar"
    sleep 2
  done
  fail "no respondió en $START_WAIT_S s"
}

create_user() { # true|false (opción de subtítulos embebidos) → imprime "uuid/contraseña-cifrada"
  local body
  body=$(jq -n --argjson on "$1" '{password: "smoke-test-1", config: {
    embeddedSubtitles: $on, sortCriteria: {global: []}, formatter: {id: "torrentio"},
    services: [{id: "realdebrid", enabled: true,
      credentials: {apiKey: "FAKEKEYFAKEKEYFAKEKEYFAKEKEYFAKEKEYFAKEKEYFAKEKEYFAKE"}}],
    presets: [{type: "knaben", instanceId: "kn1", enabled: true,
      options: {name: "Knaben", timeout: 5000, resources: ["stream"]}}]}}')
  curl -fsS -m 60 -X POST "$URL/api/v1/user" -H 'content-type: application/json' -d "$body" |
    jq -er '.data | "\(.uuid)/\(.encryptedPassword)"'
}

resources() { # "uuid/contraseña" → nombres de los recursos del manifiesto, uno por línea
  curl -fsS -m 60 "$URL/stremio/$1/manifest.json" |
    jq -er '.resources[] | if type == "string" then . else .name end'
}

check_feature() {
  local on off listed
  on=$(create_user true) || fail "no se pudo crear la configuración con la opción"
  resources "$on" | grep -qx stream || fail "el manifiesto no declara stream"
  resources "$on" | grep -qx subtitles ||
    fail "el manifiesto no declara subtitles con la opción activada"
  curl -fsS -m 60 "$URL/stremio/$on/subtitles/movie/tt0111161.json" |
    jq -e '.subtitles | type == "array"' >/dev/null || fail "la ruta de subtítulos no da una lista"
  off=$(create_user false) || fail "no se pudo crear la configuración sin la opción"
  listed=$(resources "$off") || fail "el manifiesto sin la opción no carga"
  ! grep -qx subtitles <<<"$listed" ||
    fail "el manifiesto declara subtitles sin la opción (la prueba no distingue nada)"
}

echo "HUMO 1/3: arranque con datos vacíos"
docker volume create "$VOLUME" >/dev/null
start "$IMAGE"
wait_version "$VERSION"
echo "HUMO 2/3: subtítulos embebidos en el manifiesto"
check_feature

if [ -n "$PREVIOUS" ]; then
  echo "HUMO 3/3: actualización sobre datos de $PREVIOUS"
  docker rm -f "$NAME" >/dev/null
  docker volume rm "$VOLUME" >/dev/null
  docker volume create "$VOLUME" >/dev/null
  start "$PREVIOUS"
  wait_version ''
  kept=$(create_user true) || fail "no se pudo crear la configuración en la imagen anterior"
  docker stop -t 30 "$NAME" >/dev/null
  start "$IMAGE"
  wait_version "$VERSION"
  resources "$kept" | grep -qx subtitles || fail "la configuración anterior no sobrevivió"
  check_feature
else
  echo "HUMO 3/3: sin imagen anterior, no se prueba la actualización"
fi
echo "HUMO: bien"

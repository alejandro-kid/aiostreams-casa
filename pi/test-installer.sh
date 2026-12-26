#!/usr/bin/env bash
# Banco de pruebas de casa-update.sh en un portátil: un compose de usar y tirar, un registro local
# y un versions.log de mentira. No toca ninguna Pi.
# Uso: test-installer.sh <imagen-instalada> <imagen-nueva-buena>   (ambas ya en el Docker local)
set -euo pipefail

OLD_SRC=${1:?falta la imagen de partida}
GOOD=${2:?falta la imagen nueva buena}
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
SVC=casa-itest
REG=localhost:5005
OLD=casa-itest-old:v2.39.3-old
export CASA_DIR=$T

cleanup() {
  (cd "$T" && docker compose down -t 5 >/dev/null 2>&1) || true
  docker rm -f casa-itest-registry >/dev/null 2>&1 || true
  docker images --format '{{.Repository}}:{{.Tag}}' | grep -E "^($REG/casa|casa-itest-)" |
    xargs -r docker rmi >/dev/null 2>&1 || true
  docker run --rm -v "$T:/w" busybox sh -c 'rm -rf /w/* /w/.[!.]*' >/dev/null 2>&1 || true
  rm -rf "$T"
}
trap cleanup EXIT

pass=0
ok() { pass=$((pass + 1)); echo "  bien: $*"; }
ko() { echo "  FALLO: $*" >&2; cat "$T/out" >&2 || true; tail -n 25 "$T/casa/log" >&2 || true; exit 1; }
run() { "$HERE/casa-update.sh" "$@" >"$T/out" 2>&1; }
image_in_compose() { sed -n 's/^    image: //p' "$T/compose.yaml"; }
container_id() { docker inspect -f '{{.Id}}' "$SVC"; }
ip() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$SVC" | awk '{print $1}'; }
publish() { # imagen local, nombre en el registro → referencia con digest
  docker tag "$1" "$REG/$2"
  docker push -q "$REG/$2" >/dev/null
  echo "$REG/$2@$(docker inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$REG/$2" |
    grep "^$REG/" | head -n 1 | sed 's/.*@//')"
}
variant() { # etiqueta → otra imagen buena con distinto digest
  printf 'FROM %s\nLABEL casa.itest=%s\n' "$GOOD" "$1" | docker build -q -t "casa-itest-$1" - >/dev/null
  publish "casa-itest-$1" "casa:$1"
}
nbak() { find "$T" -maxdepth 1 -name 'data.bak-casa-*' | wc -l; }
offer() { echo "2026-01-01T00:00:00Z $1 abcdef123 $2" >>"$T/versions.log"; }
config_loads() { curl -fsS -m 30 "http://$(ip):3000/stremio/$user/manifest.json" | jq -e '.resources' >/dev/null; }
untouched() { [ "$(container_id)" = "$1" ] && [ "$(image_in_compose)" = "$OLD" ]; }
back_on_old() { [ "$(image_in_compose)" = "$OLD" ] && [ ! -e "$T/casa/pending" ] && config_loads; }

echo "Preparando: registro local, imágenes y servicio de partida"
docker run -d --name casa-itest-registry -p 127.0.0.1:5005:5000 registry:2 >/dev/null
docker tag "$OLD_SRC" "$OLD"
mkdir "$T/bad"
printf 'FROM busybox\nCMD ["sh","-c","echo x > /app/data/poison; exit 1"]\n' >"$T/bad/Dockerfile"
docker build -q -t casa-itest-bad "$T/bad" >/dev/null
bad_ref=$(publish casa-itest-bad casa:v2.39.4-bad)
good_ref=$(publish "$GOOD" casa:v2.39.3-good)
kill_ref=$(variant v2.39.3-kill)
kill2_ref=$(variant v2.39.3-kill2)
down_ref=$(variant v2.39.2-down)
printf 'FROM casa-itest-bad\nLABEL casa.itest=bad2\n' | docker build -q -t casa-itest-bad2 - >/dev/null
bad2_ref=$(publish casa-itest-bad2 casa:v2.39.5-bad2)

mkdir "$T/data" "$T/casa" "$T/up" "$T/api" "$T/api/releases" "$T/api/releases/tags"
git -C "$T/up" init -q
git -C "$T/up" -c user.name=t -c user.email=t@t commit -q --allow-empty -m x
git -C "$T/up" tag v2.39.3
cat >"$T/compose.yaml" <<EOF
services:
  $SVC:
    image: $OLD
    container_name: $SVC
    restart: unless-stopped
    user: "$(id -u):$(id -g)"
    environment:
      SECRET_KEY: $(openssl rand -hex 32)
      BASE_URL: http://127.0.0.1:3000
    volumes:
      - ./data:/app/data
EOF
cat >"$T/casa/config" <<EOF
SERVICE=$SVC
VERSIONS_URL=file://$T/versions.log
UPSTREAM_GIT_URL=$T/up
UPSTREAM_API_URL=file://$T/api
LOAD_MAX=999
LOAD_CALM_S=2
HEALTH_WAIT_S=240
MIN_FREE_MB=100
EOF
echo '# vacío' >"$T/versions.log"
(cd "$T" && docker compose up -d >/dev/null 2>&1)
for _ in $(seq 60); do curl -fsS -m 3 "http://$(ip):3000/api/v1/status" >/dev/null 2>&1 && break; sleep 2; done
user=$(curl -fsS -m 60 -X POST "http://$(ip):3000/api/v1/user" -H 'content-type: application/json' \
  -d '{"password":"itest-pass-1","config":{"sortCriteria":{"global":[]},"formatter":{"id":"torrentio"},"services":[{"id":"realdebrid","enabled":true,"credentials":{"apiKey":"FAKEKEYFAKEKEYFAKEKEYFAKEKEYFAKEKEYFAKEKEYFAKEKEYFAKE"}}],"presets":[{"type":"knaben","instanceId":"kn1","enabled":true,"options":{"name":"Knaben","timeout":5000,"resources":["stream"]}}]}}' |
  jq -er '.data | "\(.uuid)/\(.encryptedPassword)"') || ko "no se pudo crear la configuración de partida"
config_loads || ko "la configuración de partida no carga"

echo "1. versions.log sin ninguna línea válida"
id0=$(container_id)
run apply && ko "apply debía fallar"
untouched "$id0" || ko "tocó el servicio"
echo 'esto no es una línea válida' >>"$T/versions.log"
run apply && ko "apply debía fallar con una línea mal formada"
untouched "$id0" || ko "tocó el servicio"
ok "no hace nada y lo dice"

echo "2. imagen que no arranca"
echo '# limpio' >"$T/versions.log"
offer v2.39.4 "$bad_ref"
run check
grep -q 'hay imagen nueva' "$T/out" || ko "check no vio la imagen nueva"
untouched "$id0" || ko "check tocó el servicio"
run apply && ko "apply debía fallar"
back_on_old || ko "no quedó como estaba"
[ ! -e "$T/data/poison" ] || ko "data no se restauró"
ls "$T"/data.failed-casa-*/poison >/dev/null 2>&1 || ko "la imagen mala no llegó a arrancar sobre data (la prueba no prueba nada)"
grep -qxF "${bad_ref##*@}" "$T/casa/bad-digests" || ko "no apuntó la imagen mala"
grep -q 'AVISO: AIOStreams: actualización revertida' "$T/casa/log" || ko "no avisó"
id1=$(container_id)
run apply || ko "el segundo apply debía salir sin error"
grep -q 'marcada como mala' "$T/out" && untouched "$id1" || ko "reintentó la imagen mala"
ok "todo como estaba, apuntada y sin reintento"

echo "3. Pi cargada"
offer v2.39.3 "$kill_ref"
sed -i 's/^LOAD_MAX=.*/LOAD_MAX=0/' "$T/casa/config"
echo 'LOAD_WAIT_S=8' >>"$T/casa/config"
run apply && ko "apply debía retirarse"
untouched "$id1" || ko "tocó el servicio con carga alta"
sed -i 's/^LOAD_MAX=.*/LOAD_MAX=999/' "$T/casa/config"
ok "se retira sin parar el servicio"

echo "4. muerte súbita con el servicio parado, antes de cambiar nada"
backups=$(nbak)
CASA_TEST_KILL_AT=stopped run apply && ko "debía morir"
[ -e "$T/casa/pending" ] || ko "no dejó diario"
run check
[ "$(docker inspect -f '{{.State.Running}}' "$SVC")" = false ] || ko "check no debe arrancar nada"
run recover || ko "recover falló"
back_on_old || ko "no quedó como estaba"
[ "$(nbak)" = "$backups" ] || ko "dejó una copia a medias"
ok "recover arranca lo de antes y limpia"

echo "5. señal de parada tras cambiar la imagen"
CASA_TEST_KILL_AT=switched CASA_TEST_SIGNAL=TERM run apply && ko "debía salir con error"
back_on_old || ko "no se deshizo sola"
! grep -qxF "${kill_ref##*@}" "$T/casa/bad-digests" || ko "una interrupción no debe marcar la imagen como mala"
ok "se deshace sola y permite reintentar"

echo "6. muerte súbita con la versión nueva arrancada, y otra a mitad de deshacer"
CASA_TEST_KILL_AT=started run apply && ko "debía morir"
[ "$(image_in_compose)" = "$kill_ref" ] && [ -e "$T/casa/pending" ] || ko "estado inesperado tras morir"
CASA_TEST_KILL_AT=restore-copied run recover && ko "recover debía morir"
[ -e "$T/casa/pending" ] || ko "perdió el diario"
run recover || ko "el segundo recover falló"
back_on_old || ko "no quedó como estaba"
grep -qxF "${kill_ref##*@}" "$T/casa/bad-digests" || ko "tras dos interrupciones debía marcarla como mala"
ok "recover se puede repetir, y a la segunda interrupción no se reintenta"

echo "6b. muerte súbita entre restaurar y arrancar, y diario ilegible"
offer v2.39.3 "$kill2_ref"
CASA_TEST_KILL_AT=started run apply && ko "debía morir"
CASA_TEST_KILL_AT=restored run recover && ko "recover debía morir"
[ -e "$T/casa/pending" ] || ko "borró el diario antes de arrancar el servicio"
[ -z "$(docker ps -aq --filter "name=^/$SVC\$")" ] || ko "estado inesperado: el contenedor existe"
run recover || ko "recover no arrancó el servicio"
back_on_old || ko "no quedó como estaba"
docker stop -t 10 "$SVC" >/dev/null
: >"$T/casa/pending"
run recover || ko "recover falló con un diario vacío"
back_on_old || ko "un diario vacío dejó el servicio parado"
ok "el diario dura hasta que el servicio responde"

echo "7. versión anterior a la instalada"
offer v2.39.2 "$down_ref"
id2=$(container_id)
run apply || ko "debía salir sin error"
grep -q 'es anterior a la instalada' "$T/out" && untouched "$id2" || ko "instalaría una versión anterior"
ok "no baja de versión"

echo "8. imagen buena"
offer v2.39.3 "$good_ref"
run apply || ko "apply falló"
[ "$(image_in_compose)" = "$good_ref" ] && [ ! -e "$T/casa/pending" ] || ko "compose no apunta a la imagen nueva"
config_loads || ko "la configuración no sobrevivió"
[ -d "$(sed -n 's/^DATA_BACKUP=//p' "$T/casa/state")" ] || ko "no hay copia de data"
run apply || ko "apply al día debía salir sin error"
grep -q 'al día' "$T/out" || ko "no reconoce que está al día"
ok "actualiza, conserva la configuración y deja copia"

echo "8b. un intento fallido después no se lleva la copia de la vuelta atrás"
kept=$(sed -n 's/^DATA_BACKUP=//p' "$T/casa/state")
offer v2.39.5 "$bad2_ref"
run apply && ko "apply debía fallar"
[ "$(image_in_compose)" = "$good_ref" ] && config_loads || ko "no quedó en la versión buena"
[ -d "$kept" ] || ko "borró la copia registrada"
[ "$(nbak)" -le 2 ] || ko "acumula copias de intentos fallidos"
ok "conserva la copia buena y borra la del intento"

echo "9. vuelta atrás"
id3=$(container_id)
run rollback && ko "rollback sin --yes debía negarse"
docker rmi "$OLD" >/dev/null
run rollback --yes && ko "rollback sin la imagen anterior debía negarse"
[ "$(container_id)" = "$id3" ] || ko "tocó el servicio sin tener a qué volver"
docker tag "$OLD_SRC" "$OLD"
run rollback --yes || ko "rollback falló"
back_on_old || ko "no volvió"
run rollback --yes && ko "una segunda vuelta atrás debía negarse"
back_on_old || ko "la segunda vuelta atrás tocó algo"
run apply || ko "apply debía salir sin error"
grep -q 'marcada como mala' "$T/out" || ko "reinstalaría la imagen de la que se volvió"
ok "vuelve una vez, y no reinstala sola"

echo "10. aviso de retraso"
run check
! grep -q 'se queda atrás' "$T/casa/log" || ko "avisó sin retraso"
git -C "$T/up" tag v2.40.0
git -C "$T/up" tag v2.41.0
echo '{"published_at":"2026-01-01T00:00:00Z"}' >"$T/api/releases/tags/v2.40.0"
run check
grep -q 'AVISO: AIOStreams se queda atrás' "$T/casa/log" || ko "no avisó del retraso"
run check
[ "$(grep -c 'AVISO: AIOStreams se queda atrás' "$T/casa/log")" = 1 ] || ko "repitió el aviso"
ok "avisa una sola vez, contando desde la primera versión sin instalar"

echo "Banco de pruebas: $pass casos bien"

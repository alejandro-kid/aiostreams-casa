#!/usr/bin/env bash
# casa-update.sh — instala en la Pi la imagen de casa publicada, de forma reversible.
#
#   check      mira si hay imagen nueva y si la Pi se está quedando atrás; no toca nada
#   apply      instala la imagen nueva: descarga, copia `data`, cambia la imagen, espera a que
#              responda con la versión esperada y, si no, lo deja todo como estaba
#   rollback   vuelve a la imagen anterior y a la copia de `data` de antes de la última instalación
#   recover    termina (deshaciéndola) una operación que se quedó a medias; se ejecuta sola al
#              empezar `apply` y `rollback`, al morir el script y en cada arranque de la Pi
#   status     muestra qué hay instalado y el último resultado
#
# No compila ni combina nada: solo sabe de imágenes, `data`, salud y vuelta atrás.
# Configuración (opcional) en $CASA_DIR/casa/config, con líneas VARIABLE=valor.
#
# Antes de parar el servicio escribe un diario ($CASA_DIR/casa/pending). Mientras exista, cualquier
# salida del script —error, señal, corte de luz— acaba en `recover`, que devuelve la Pi al estado
# anterior. Solo se borra cuando la versión nueva responde o cuando la vuelta atrás ha terminado.
set -euo pipefail
trap '' PIPE

CASA_DIR=${CASA_DIR:-/opt/aiostreams}
STATE_DIR=$CASA_DIR/casa

SERVICE=aiostreams
APP_PORT=3000
VERSIONS_URL=https://raw.githubusercontent.com/alejandro-kid/aiostreams-casa/main/versions.log
UPSTREAM_GIT_URL=https://github.com/Viren070/AIOStreams.git
UPSTREAM_API_URL=https://api.github.com/repos/Viren070/AIOStreams
NTFY_URL=           # p. ej. https://ntfy.sh/<tema-aleatorio>; vacío = sin avisos
MIN_FREE_MB=2048    # espacio libre mínimo para empezar a descargar
PULL_TIMEOUT_S=3600 # tope para la descarga de la imagen
LOAD_MAX=1.5        # carga por debajo de la cual se considera que la Pi está tranquila
LOAD_CALM_S=120     # tiempo seguido que debe estar tranquila antes de parar el servicio
LOAD_WAIT_S=1800    # cuánto se espera a que se tranquilice antes de retirarse
HEALTH_WAIT_S=1200  # cuánto se espera a que una versión responda y esté sana
LAG_DAYS=14         # aviso si hay una estable oficial sin instalar desde hace más de estos días
KEEP_BACKUPS=2
# shellcheck disable=SC1091
[ ! -f "$STATE_DIR/config" ] || . "$STATE_DIR/config"

COMPOSE_FILE=$CASA_DIR/compose.yaml
COMPOSE_TMP=$CASA_DIR/.compose.casa-tmp.yaml
DATA_DIR=$CASA_DIR/data
DATA_TMP=$CASA_DIR/data.restore-tmp
STATE_FILE=$STATE_DIR/state
PENDING=$STATE_DIR/pending
BAD_FILE=$STATE_DIR/bad-digests
LOG_FILE=$STATE_DIR/log
LINE_RE='^[0-9TZ:-]+ v[0-9]+\.[0-9]+\.[0-9]+ [0-9a-f]{7,40} [a-z0-9.:/-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}$'

# Nada de esto puede tumbar el script: se llama con el servicio parado.
log() {
  echo "$*" 2>/dev/null || true
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >>"$LOG_FILE" 2>/dev/null || true
}

notify() { # título, texto → 0 si se envió (o no hay canal configurado)
  log "AVISO: $1 — $2"
  [ -n "$NTFY_URL" ] || return 0
  curl -fsS -m 15 -H "Title: $1" -d "$2" "$NTFY_URL" >/dev/null 2>&1 && return 0
  log "no se pudo enviar el aviso"
  return 1
}

die() {
  log "ERROR: $*"
  exit 1
}

compose() { (cd "$CASA_DIR" && docker compose "$@"); }

# Solo para el banco de pruebas: mata el script en un punto con nombre.
tp() {
  [ "${CASA_TEST_KILL_AT:-}" != "$1" ] || kill -s "${CASA_TEST_SIGNAL:-KILL}" $$ "$BASHPID"
}

# --- estado y diario --------------------------------------------------------------------------

kv_get() { # fichero clave
  [ -f "$1" ] || return 0
  sed -n "s/^$2=//p" "$1" | tail -n 1
}

state_get() { kv_get "$STATE_FILE" "$1"; }

state_set() { # clave valor
  touch "$STATE_FILE"
  { grep -v "^$1=" "$STATE_FILE" || true; echo "$1=$2"; } >"$STATE_FILE.tmp" &&
    mv "$STATE_FILE.tmp" "$STATE_FILE"
}

# El diario tiene que sobrevivir a un apagón: se vuelca a disco antes y después de renombrarlo.
journal_write() { # fase, imagen a la que volver, imagen que se deja, copia de data, copia de compose, motivo, fase de origen
  printf 'PHASE=%s\nKEEP_IMAGE=%s\nDROP_IMAGE=%s\nBACKUP=%s\nCOMPOSE_BACKUP=%s\nWHY=%s\nORIGIN=%s\n' \
    "$@" >"$PENDING.tmp" && sync && mv "$PENDING.tmp" "$PENDING" && sync
}

container_gone() { # 0 solo si Docker contesta y no hay contenedor con ese nombre
  local found
  found=$(docker ps -aq --filter "name=^/${SERVICE}\$") || return 1
  [ -z "$found" ]
}

# --- compose ----------------------------------------------------------------------------------

image_line() { # número de la línea `image:` del servicio
  awk -v svc="$SERVICE" '
    /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { inside = ($1 == svc ":") }
    inside && /^    image:/ { print NR; exit }' "$COMPOSE_FILE"
}

current_image() {
  local n
  n=$(image_line)
  [ -n "$n" ] || die "no encuentro la imagen del servicio $SERVICE en $COMPOSE_FILE"
  sed -n "${n}s/^    image:[[:space:]]*//p" "$COMPOSE_FILE" | tr -d "\"'"
}

install_compose() { # sustituye compose.yaml por $COMPOSE_TMP solo si es válido; nunca lo deja a medias
  chown --reference="$COMPOSE_FILE" "$COMPOSE_TMP" 2>/dev/null || true
  chmod --reference="$COMPOSE_FILE" "$COMPOSE_TMP" || return 1
  compose -f "$COMPOSE_TMP" config -q >/dev/null 2>&1 || { rm -f "$COMPOSE_TMP"; return 1; }
  mv -f "$COMPOSE_TMP" "$COMPOSE_FILE"
}

set_image() { # referencia nueva
  local n
  n=$(image_line)
  [ -n "$n" ] || return 1
  awk -v n="$n" -v ref="$1" 'NR == n { print "    image: " ref; next } { print }' \
    "$COMPOSE_FILE" >"$COMPOSE_TMP" || return 1
  install_compose
}

image_tag() { # referencia → etiqueta oficial (vX.Y.Z), o vacío
  sed -nE 's/^.*:(v[0-9]+\.[0-9]+\.[0-9]+)(-[^@:]*)?(@.*)?$/\1/p' <<<"$1"
}

is_older() { # etiqueta, otra → 0 si la primera es estrictamente anterior
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" = "$2" ]
}

# --- candidata --------------------------------------------------------------------------------

candidate_line() { # última línea publicada, validada
  local line
  line=$(curl -fsS -m 30 "$VERSIONS_URL" | awk '!/^#/ && NF { last = $0 } END { print last }') ||
    return 1
  [[ "$line" =~ $LINE_RE ]] || return 1
  echo "$line"
}

is_bad() { # referencia
  [ -f "$BAD_FILE" ] && grep -qxF "${1##*@}" "$BAD_FILE"
}

mark_bad() {
  is_bad "$1" || echo "${1##*@}" >>"$BAD_FILE"
}

# --- disco, carga y salud ---------------------------------------------------------------------

free_mb() { df -Pm "$CASA_DIR" | awk 'NR == 2 { print $4 }'; }

load_now() { cut -d' ' -f1 /proc/loadavg; }

wait_calm() { # 0 si la carga estuvo por debajo de LOAD_MAX durante LOAD_CALM_S seguidos
  local calm_since='' deadline=$((SECONDS + LOAD_WAIT_S))
  while [ $SECONDS -lt $deadline ]; do
    if awk -v l="$(load_now)" -v m="$LOAD_MAX" 'BEGIN { exit !(l < m) }'; then
      [ -n "$calm_since" ] || calm_since=$SECONDS
      [ $((SECONDS - calm_since)) -lt "$LOAD_CALM_S" ] || return 0
    else
      calm_since=''
    fi
    sleep 5
  done
  return 1
}

running_version() { # versión que responde el servicio, o vacío
  local ip
  ip=$(docker container inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$SERVICE" \
    2>/dev/null | awk '{ print $1 }') || true
  [ -n "$ip" ] || return 0
  curl -fsS -m 5 "http://$ip:$APP_PORT/api/v1/status" 2>/dev/null |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["data"]["version"])' 2>/dev/null || true
}

# Traefik no enruta a un contenedor que Docker no da por sano: no basta con que responda.
health() {
  docker container inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$SERVICE" \
    2>/dev/null || echo missing
}

wait_up() { # versión esperada (vacío = cualquiera) → 0 si responde con ella y Docker lo da por sano
  local got state restarts deadline=$((SECONDS + HEALTH_WAIT_S))
  while [ $SECONDS -lt $deadline ]; do
    got=$(running_version)
    if [ -n "$got" ]; then
      [ -z "$1" ] || [ "$got" = "$1" ] || { log "responde como $got y se esperaba $1"; return 1; }
      state=$(health)
      [ "$state" != healthy ] && [ "$state" != none ] || return 0
    fi
    restarts=$(docker container inspect -f '{{.RestartCount}}' "$SERVICE" 2>/dev/null || echo 0)
    [ "$restarts" -lt 3 ] || { log "el contenedor se reinicia sin llegar a arrancar"; return 1; }
    sleep 10
  done
  log "no respondió sano en $HEALTH_WAIT_S s (versión: ${got:-ninguna}, salud: $(health))"
  return 1
}

start_service() {
  local try
  for try in 1 2 3; do
    compose up -d --no-deps "$SERVICE" >/dev/null 2>&1 && return 0
    log "no se pudo arrancar $SERVICE (intento $try)"
    sleep 10
  done
  return 1
}

# --- copias y vuelta atrás --------------------------------------------------------------------

need_owner() { # copiar y restaurar `data` exige poder conservar a su dueño
  [ "$(id -u)" = 0 ] || [ -z "$(find "$DATA_DIR" -maxdepth 1 ! -user "$(id -u)" -print -quit)" ] ||
    die "data pertenece a otro usuario: ejecútalo con sudo"
}

prune() { # patrón, cuántas conservar
  local old
  # shellcheck disable=SC2012,SC2086
  ls -1d $1 2>/dev/null | sort -r | tail -n +$(($2 + 1)) | while read -r old; do
    [ "$old" != "$(state_get DATA_BACKUP)" ] || continue # la copia de la vuelta atrás no se toca
    rm -rf "$old"
    log "borrado: $old"
  done
}

# Deja `data` y compose.yaml como antes. No destruye nada hasta tener la copia lista al lado, y se
# puede repetir tras una interrupción en cualquier punto.
put_back() { # imagen, copia de data, copia de compose (puede ir vacía)
  [ -d "$2" ] || { log "no existe la copia $2"; return 1; }
  rm -rf "$DATA_TMP"
  cp -a "$2" "$DATA_TMP" && sync ||
    { rm -rf "$DATA_TMP"; log "no se pudo preparar la copia de data"; return 1; }
  tp restore-copied
  docker logs --tail 200 "$SERVICE" >"$STATE_DIR/last-failed-container.log" 2>&1 || true
  compose stop "$SERVICE" >/dev/null 2>&1 || true
  compose rm -f "$SERVICE" >/dev/null 2>&1 || true
  container_gone || { log "no se pudo quitar el contenedor (¿Docker no responde?)"; return 1; }
  if [ -n "$3" ] && [ -f "$3" ]; then
    cp -p "$3" "$COMPOSE_TMP" && install_compose || { log "no se pudo restaurar compose.yaml"; return 1; }
  else
    set_image "$1" || { log "no se pudo restaurar la imagen en compose.yaml"; return 1; }
  fi
  if [ -d "$DATA_DIR" ]; then
    mv "$DATA_DIR" "$CASA_DIR/data.failed-casa-$(date -u +%Y%m%dT%H%M%SZ)" ||
      { log "no se pudo apartar data"; return 1; }
  fi
  mv "$DATA_TMP" "$DATA_DIR" || { log "no se pudo colocar la copia de data"; return 1; }
  sync
}

# Termina, deshaciéndola, la operación que haya en el diario. 0 si no había nada o la Pi quedó
# con la versión de antes respondiendo.
recover() (
  set +e
  [ -f "$PENDING" ] || exit 0
  phase=$(kv_get "$PENDING" PHASE)
  keep=$(kv_get "$PENDING" KEEP_IMAGE)
  drop=$(kv_get "$PENDING" DROP_IMAGE)
  backup=$(kv_get "$PENDING" BACKUP)
  compose_backup=$(kv_get "$PENDING" COMPOSE_BACKUP)
  why=$(kv_get "$PENDING" WHY)
  origin=$(kv_get "$PENDING" ORIGIN)
  log "deshaciendo una operación a medias (${why:-?}, fase ${phase:-ilegible}): se vuelve a ${keep:-lo que diga compose.yaml}"

  if [ "$phase" = starting ]; then
    : # data y compose.yaml ya están como antes; solo falta arrancar
  elif [ "$phase" = copying ]; then
    # compose.yaml y data no se han tocado; la copia puede estar a medias.
    rm -rf "$backup"
    origin=copying
  elif [ "$phase" != switched ]; then
    # Diario ilegible (apagón al escribirlo por primera vez): aún no se había cambiado nada.
    origin=copying
    why=apply
  else
    origin=switched
    if ! put_back "$keep" "$backup" "$compose_backup"; then
      notify "AIOStreams: hay que mirarlo a mano" \
        "No se pudo volver a $(image_tag "$keep") tras un fallo ($why). El servicio puede estar parado. En la Pi: sudo $CASA_DIR/casa-update.sh recover"
      state_set LAST_RESULT "FALLO: vuelta atrás incompleta ($why)"
      exit 1
    fi
    if [ "$why" = apply ] && ! is_bad "$drop"; then
      # Interrumpida sin saber si la imagen era mala: se permite un segundo intento, no más.
      if [ "$(state_get INTERRUPTED)" = "$drop" ]; then mark_bad "$drop"; else state_set INTERRUPTED "$drop"; fi
    fi
  fi
  # El diario no se borra hasta que el servicio responde: si esto muere aquí, se reintenta arrancar.
  journal_write starting "$keep" "$drop" "$backup" "$compose_backup" "$why" "$origin"
  phase=$origin
  tp restored

  start_service
  if wait_up ''; then
    rm -f "$PENDING"
    if [ "$why" = apply ] && [ "$phase" = switched ]; then
      is_bad "$drop" && docker rmi "$drop" >/dev/null 2>&1
      rm -rf "$backup" # la copia de un intento fallido no es la de la última instalación buena
    fi
    prune "$CASA_DIR/data.failed-casa-*" 1
    if [ "$why" = rollback ]; then
      state_set LAST_RESULT "vuelta atrás a $keep"
      notify "AIOStreams: vuelta atrás hecha" "Corre $(image_tag "$keep") con los datos de antes de actualizar."
    elif [ "$phase" = copying ]; then
      state_set LAST_RESULT "actualización cancelada antes de cambiar nada; sigue $keep"
      notify "AIOStreams: actualización cancelada" "Se interrumpió antes de cambiar nada. Sigue $(image_tag "$keep")."
    else
      state_set LAST_RESULT "revertido: $drop no quedó instalada; sigue $keep"
      notify "AIOStreams: actualización revertida" \
        "$(image_tag "$drop") no quedó instalada. Sigue $(image_tag "$keep") con sus datos."
    fi
    exit 0
  fi
  state_set LAST_RESULT "FALLO: $keep no responde tras la vuelta atrás ($why)"
  notify "AIOStreams CAÍDO" "Tras un fallo ($why) se restauró $(image_tag "$keep"), pero no responde. Hay que mirarlo a mano: sudo $CASA_DIR/casa-update.sh recover"
  exit 1
)

on_exit() {
  local code=$?
  trap - EXIT
  trap '' HUP INT TERM # la vuelta atrás no se interrumpe
  [ ! -f "$PENDING" ] || { recover || code=1; [ "$code" -ne 0 ] || code=1; }
  exit "$code"
}

guard() { # a partir de aquí, morir con una operación a medias la deshace
  trap on_exit EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# --- órdenes ----------------------------------------------------------------------------------

lag_check() { # avisa si hay una estable oficial sin instalar desde hace más de LAG_DAYS
  local installed pending tag oldest when age_d
  installed=$(image_tag "$(current_image)")
  [ -n "$installed" ] || { log "no sé qué versión oficial hay instalada; no se mira el retraso"; return 0; }
  pending=$(git ls-remote --tags --refs "$UPSTREAM_GIT_URL" 'v*' 2>/dev/null | sed 's#.*refs/tags/##' |
    grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V) || pending=''
  [ -n "$pending" ] || { log "no se pudieron consultar las versiones oficiales"; return 0; }
  oldest='' when=''
  for tag in $pending; do
    is_older "$installed" "$tag" || continue
    oldest=$tag
    when=$(curl -fsS -m 30 -A aiostreams-casa "$UPSTREAM_API_URL/releases/tags/$tag" 2>/dev/null |
      python3 -c 'import json, sys; print(json.load(sys.stdin)["published_at"])' 2>/dev/null) || when=''
    [ -z "$when" ] || break # una etiqueta sin publicación no cuenta: se mira la siguiente
  done
  [ -n "$oldest" ] || return 0
  [ -n "$when" ] || { log "no se pudo consultar la fecha de las versiones posteriores a $installed"; return 0; }
  age_d=$((($(date -u +%s) - $(date -u -d "$when" +%s)) / 86400))
  log "instalada $installed; la oficial $oldest salió hace $age_d días"
  if [ "$age_d" -gt "$LAG_DAYS" ] && [ "$(state_get LAG_NOTIFIED)" != "$oldest" ]; then
    if notify "AIOStreams se queda atrás" \
      "La oficial $oldest salió hace $age_d días y la Pi sigue en $installed. Mira el repositorio aiostreams-casa: el flujo puede estar apagado o haber un conflicto."; then
      state_set LAG_NOTIFIED "$oldest"
    fi
  fi
}

cmd_check() {
  local line ref current
  current=$(current_image)
  if [ -f "$PENDING" ]; then
    notify "AIOStreams: operación a medias" \
      "Hay una actualización sin terminar. En la Pi: sudo $CASA_DIR/casa-update.sh recover" || true
    return 0
  fi
  lag_check
  line=$(candidate_line) || { log "no se pudo leer una línea válida de $VERSIONS_URL"; return 0; }
  ref=${line##* }
  if [ "$ref" = "$current" ]; then
    log "al día: $current"
  elif is_bad "$ref"; then
    log "la última publicada ($ref) está marcada como mala; sigue $current"
  elif is_older "$(image_tag "$ref")" "$(image_tag "$current")"; then
    log "la última publicada ($ref) es anterior a la instalada ($current); no se instala"
  else
    log "hay imagen nueva: $ref (instalada: $current)"
    if [ "$(state_get CANDIDATE_NOTIFIED)" != "$ref" ]; then
      if notify "AIOStreams: versión lista" \
        "$(image_tag "$ref") lista para instalar. En la Pi: sudo systemctl start casa-apply.service (corte de 10-15 min)."; then
        state_set CANDIDATE_NOTIFIED "$ref"
      fi
    fi
  fi
}

cmd_apply() {
  local line ref current tag need_mb stamp backup compose_backup older
  need_owner
  recover || die "no se pudo terminar la operación anterior; no se empieza otra"
  current=$(current_image)
  line=$(candidate_line) || die "no se pudo leer una línea válida de $VERSIONS_URL; no se toca nada"
  ref=${line##* }
  tag=$(image_tag "$ref")
  if [ "$ref" = "$current" ]; then
    log "al día: $current"
    return 0
  fi
  if is_bad "$ref"; then
    log "$ref está marcada como mala; no se reintenta"
    return 0
  fi
  if is_older "$tag" "$(image_tag "$current")"; then
    log "$ref es anterior a la instalada ($current); no se instala"
    return 0
  fi
  docker image inspect "$current" >/dev/null 2>&1 ||
    die "la imagen instalada ($current) no está en local: no habría a qué volver"
  if [ "$(free_mb)" -lt "$MIN_FREE_MB" ]; then
    notify "AIOStreams: poco disco" \
      "Quedan $(free_mb) MB libres y hacen falta $MIN_FREE_MB para actualizar a $tag." || true
    die "poco disco: $(free_mb) MB libres"
  fi

  log "descargando $ref (el servicio sigue en marcha)"
  timeout "$PULL_TIMEOUT_S" docker pull -q "$ref" >/dev/null || die "no se pudo descargar $ref"

  # Hacen falta la copia de data, otra para una posible vuelta atrás y lo que crezca al migrar.
  need_mb=$(($(du -sm "$DATA_DIR" | cut -f1) * 3 + 200))
  if [ "$(free_mb)" -lt "$need_mb" ]; then
    notify "AIOStreams: poco disco" \
      "Tras descargar $tag quedan $(free_mb) MB y hacen falta $need_mb para copiar data con margen." || true
    die "poco disco tras la descarga: $(free_mb) MB libres, hacen falta $need_mb"
  fi

  log "esperando a que la carga baje de $LOAD_MAX durante $LOAD_CALM_S s"
  if ! wait_calm; then
    notify "AIOStreams: actualización aplazada" \
      "La Pi no se tranquilizó en $((LOAD_WAIT_S / 60)) min; $tag queda descargada para el próximo intento." || true
    die "carga alta ($(load_now)); el servicio no se ha tocado"
  fi

  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  backup=$CASA_DIR/data.bak-casa-$stamp
  compose_backup=$STATE_DIR/compose.yaml.$stamp
  guard
  journal_write copying "$current" "$ref" "$backup" "$compose_backup" apply copying
  log "parando $SERVICE y copiando data a $backup"
  compose stop "$SERVICE" >/dev/null 2>&1 || die "no se pudo parar $SERVICE"
  tp stopped
  cp -a "$DATA_DIR" "$backup" || die "no se pudo copiar data"
  cp -p "$COMPOSE_FILE" "$compose_backup" || die "no se pudo copiar compose.yaml"
  sync # la copia tiene que estar en disco antes de que el diario diga que se puede volver a ella
  journal_write switched "$current" "$ref" "$backup" "$compose_backup" apply switched
  set_image "$ref" || die "no se pudo cambiar la imagen en compose.yaml"
  tp switched

  log "arrancando $ref"
  # Si Docker no llega a crear el contenedor no se sabe nada de la imagen: no se apunta como mala.
  compose up -d --no-deps "$SERVICE" >/dev/null 2>&1 || die "Docker no pudo crear el contenedor"
  tp started
  if ! wait_up "${tag#v}"; then
    mark_bad "$ref" || true
    die "$ref no arrancó: se restaura $current y la copia de data"
  fi

  rm -f "$PENDING"
  trap - EXIT
  older=$(state_get IMAGE_PREVIOUS) || true
  state_set DATA_BACKUP "$backup" || true
  state_set IMAGE_PREVIOUS "$current" || true
  state_set IMAGE_CURRENT "$ref" || true
  state_set LAST_RESULT "actualizado a $ref el $stamp" || true
  [ -z "$older" ] || [ "$older" = "$current" ] || docker rmi "$older" >/dev/null 2>&1 || true
  prune "$CASA_DIR/data.bak-casa-*" "$KEEP_BACKUPS" || true
  find "$STATE_DIR" -name 'compose.yaml.*' -mtime +30 -delete 2>/dev/null || true
  notify "AIOStreams actualizado" "Ahora corre $tag." || true
}

cmd_rollback() {
  local current previous backup
  need_owner
  recover || die "no se pudo terminar la operación anterior; no se empieza otra"
  current=$(current_image)
  previous=$(state_get IMAGE_PREVIOUS)
  backup=$(state_get DATA_BACKUP)
  [ -n "$previous" ] && [ -n "$backup" ] && [ -d "$backup" ] ||
    die "no hay una instalación anterior registrada a la que volver"
  [ "$(state_get IMAGE_CURRENT)" = "$current" ] ||
    die "compose.yaml no tiene la imagen que este script instaló la última vez; no se toca nada"
  [ "${1:-}" = --yes ] ||
    die "se perderá lo escrito en data desde $backup; repite con: rollback --yes"
  if ! docker image inspect "$previous" >/dev/null 2>&1; then
    [[ "$previous" == *@* ]] && timeout "$PULL_TIMEOUT_S" docker pull -q "$previous" >/dev/null ||
      die "la imagen anterior ($previous) ya no está en local y no se puede descargar"
  fi
  [ "$(free_mb)" -ge $(($(du -sm "$backup" | cut -f1) + 200)) ] ||
    die "poco disco para restaurar la copia: $(free_mb) MB libres"
  log "volviendo de $current a $previous con la copia $backup"
  mark_bad "$current" # para que la instalación automática no la reponga
  guard
  journal_write switched "$previous" "$current" "$backup" '' rollback switched
  # Una segunda vuelta atrás no debe deshacer esta.
  state_set IMAGE_CURRENT "$previous"
  state_set IMAGE_PREVIOUS ''
  state_set DATA_BACKUP ''
  trap - EXIT
  trap '' HUP INT TERM
  recover
}

cmd_recover() {
  need_owner
  if [ ! -f "$PENDING" ]; then
    log "no hay ninguna operación a medias"
    return 0
  fi
  recover
}

cmd_status() {
  echo "imagen en compose: $(current_image)"
  echo "versión que responde: $(running_version) (salud: $(health))"
  echo "último resultado: $(state_get LAST_RESULT)"
  echo "imagen anterior: $(state_get IMAGE_PREVIOUS)"
  echo "copia de data: $(state_get DATA_BACKUP)"
  echo "imágenes malas: $([ -f "$BAD_FILE" ] && wc -l <"$BAD_FILE" || echo 0)"
  echo "operación a medias: $([ -f "$PENDING" ] && echo SÍ || echo no)"
  echo "avisos: $([ -n "$NTFY_URL" ] && echo activados || echo desactivados)"
}

[ -f "$COMPOSE_FILE" ] || { echo "No existe $COMPOSE_FILE" >&2; exit 1; }
mkdir -p "$STATE_DIR"
case ${1:-} in
  check | apply | rollback | recover)
    exec 9>"$STATE_DIR/lock"
    # `recover` espera su turno: al arrancar puede coincidir con la comprobación diaria.
    if [ "$1" = recover ]; then wait_s=600; else wait_s=0; fi
    flock -w "$wait_s" 9 || { echo "Ya hay otra ejecución en marcha" >&2; exit 1; }
    "cmd_$1" "${@:2}"
    ;;
  status) cmd_status ;;
  *)
    echo "Uso: casa-update.sh check|apply|rollback --yes|recover|status" >&2
    exit 2
    ;;
esac

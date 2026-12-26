#!/usr/bin/env bash
# Imprime la última estable oficial (vX.Y.Z) si lleva publicada al menos MIN_AGE_HOURS.
# No imprime nada si es más reciente: se espera, por si sale otra detrás que la corrija.
set -euo pipefail

UPSTREAM=${UPSTREAM:-Viren070/AIOStreams}
MIN_AGE_HOURS=${MIN_AGE_HOURS:-72}

tag=$(git ls-remote --tags --refs "https://github.com/$UPSTREAM.git" 'v*' |
  sed 's#.*refs/tags/##' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1)
[ -n "$tag" ] || { echo "No hay etiquetas estables en $UPSTREAM" >&2; exit 1; }

auth=()
[ -z "${GH_TOKEN:-}" ] || auth=(-H "Authorization: Bearer $GH_TOKEN")
release=$(curl -fsS -m 30 -A aiostreams-casa "${auth[@]}" \
  "https://api.github.com/repos/$UPSTREAM/releases/tags/$tag")
[ "$(jq -r '.draft or .prerelease' <<<"$release")" = false ] ||
  { echo "$tag no es una versión estable publicada" >&2; exit 0; }
published=$(jq -r '.published_at' <<<"$release")
age_h=$(( ($(date -u +%s) - $(date -u -d "$published" +%s)) / 3600 ))

if [ "$age_h" -lt "$MIN_AGE_HOURS" ]; then
  echo "$tag lleva $age_h h publicada; se espera a que cumpla $MIN_AGE_HOURS h" >&2
  exit 0
fi
echo "$tag"

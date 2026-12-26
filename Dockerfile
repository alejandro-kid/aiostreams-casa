# Imagen de casa: la imagen oficial de una versión estable + el código de la rama `casa` compilado.
# Solo FROM y COPY: se construye para arm64 sin emulación. Vale mientras `casa` no cambie
# dependencias respecto a la etiqueta (lo comprueba scripts/merge-and-check.sh).
ARG BASE
FROM ${BASE}
# El código fuente de esta imagen es la etiqueta oficial combinada con la rama `casa` del fork.
LABEL org.opencontainers.image.source="https://github.com/alejandro-kid/aiostreams-casa" \
      org.opencontainers.image.description="AIOStreams oficial + rama casa de alejandro-kid/AIOStreams"
COPY core-dist /app/packages/core/dist
COPY server-dist /app/packages/server/dist
COPY frontend-dist /app/packages/frontend/dist
COPY web-dist /app/packages/web/dist

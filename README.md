# aiostreams-casa

Mantiene un [AIOStreams](https://github.com/Viren070/AIOStreams) doméstico al día: cada versión
estable oficial más unos cambios propios (subtítulos embebidos servidos como externos, rama `casa`
de [alejandro-kid/AIOStreams](https://github.com/alejandro-kid/AIOStreams)).

No es un proyecto para terceros: es la fontanería de una instalación concreta en una Raspberry Pi,
publicada porque así los flujos y las imágenes son gratuitos y auditables.

## Las tres piezas

| Pieza | Dónde | Qué hace |
| --- | --- | --- |
| El código | rama `casa` del fork | Proyecto original + cambios de casa. Solo se toca a mano si hay conflicto. |
| El constructor | este repositorio (`scripts/`, GitHub Actions) | Convierte «estable oficial + `casa`» en una imagen probada, o falla y lo explica. |
| El instalador | `pi/casa-update.sh`, en la Pi | Cambia la imagen de producción de forma reversible. |

Contrato entre constructor e instalador: la última línea de [`versions.log`](versions.log).

## El constructor

Cada día (y con «Run workflow»):

1. Mira la última estable `vX.Y.Z`. Si lleva menos de 72 h publicada, espera: una versión que se
   corrige a los dos días no llega a instalarse.
2. Combina esa etiqueta en `casa` **sin subir nada**. Con conflicto, se para y abre una incidencia
   con los ficheros.
3. Comprueba que el resultado no cambia dependencias respecto a la etiqueta. Por eso basta una
   imagen fina: `FROM` la imagen oficial + `COPY` de los `dist` compilados.
4. Compila, pasa los tests, construye la imagen y la somete a la prueba de humo: arranca, declara
   los subtítulos en el manifiesto cuando la opción está activada (y no cuando no), y se actualiza
   bien sobre los datos de la imagen publicada anterior.
5. Publica `ghcr.io/alejandro-kid/aiostreams-casa:<etiqueta>-<commit de casa>` (arm64 y amd64),
   la apunta en `versions.log` y abre una incidencia «lista para instalar».

Lo que ejecuta código ajeno (pasos 2-4) corre en un trabajo sin permisos de escritura; publicar es
otro trabajo, que solo recibe los `dist` compilados. Si algo falla, un tercero abre una incidencia
con la etapa y el final del registro.

En el portátil, como vía de emergencia: `STABLE_TAG=v2.39.3 scripts/run.sh prepare`.

Un commit en `main` cuyo mensaje contenga `[build vX.Y.Z]` fuerza esa etiqueta sin esperar las 72 h.

### Cuando hay conflicto

```sh
git fetch origin tag vX.Y.Z      # origin = proyecto original
git checkout casa && git merge vX.Y.Z
# resolver, compilar, pasar los tests
git push fork casa
```

## El instalador

```sh
sudo /opt/aiostreams/casa-update.sh check       # ¿hay versión nueva? No toca nada
sudo systemctl start casa-apply.service         # instala; corte de 10-15 min en una Pi 4 de 1 GB
journalctl -u casa-apply.service -f             # para verlo trabajar
sudo /opt/aiostreams/casa-update.sh rollback --yes
/opt/aiostreams/casa-update.sh status
```

`apply` descarga la imagen con el servicio en marcha, espera a que la Pi esté tranquila, para el
servicio, copia `data`, cambia la imagen y espera a que responda con la versión esperada y Docker
la dé por sana. Si no, restaura imagen, `compose.yaml` y `data`, apunta la imagen como mala y no la
reintenta. No baja de versión. Conserva las dos últimas copias de `data`.

Antes de parar el servicio escribe un diario. Si el script muere a mitad —un error, un corte de la
sesión, un apagón— la operación se deshace: al salir, en la siguiente ejecución o al arrancar la Pi
(`casa-recover.service`). Lanzarlo con `systemctl` evita además depender de la sesión SSH.

Unidades de systemd en `pi/`: `casa-check.timer` (comprobación diaria, avisa y no instala),
`casa-recover.service` (al arrancar) y `casa-apply.timer` (instalación automática de madrugada,
que **no** se activa sola).

Configuración opcional en `/opt/aiostreams/casa/config` (por ejemplo `NTFY_URL=` para los avisos).
Las claves y la configuración de la Pi no están en este repositorio ni en la imagen.

`pi/test-installer.sh` ejercita todo lo anterior en un portátil con un registro local.

## Licencia y código fuente

AIOStreams es AGPL-3.0. El código fuente exacto de cada imagen publicada es la etiqueta oficial
de su nombre combinada con el commit de la rama `casa` que también figura en él
(`<etiqueta>-<commit>`), ambos públicos. Los scripts de este repositorio se publican bajo la misma
licencia.

## Nota

Hecho con asistencia de IA, supervisado y probado por un ingeniero de software.

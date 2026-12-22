# INFRA-1899 · Restaurar el estado de Orca no puede tumbar el nodo

Cambio (según el dictamen de architect apartados B y C, adjunto 45518 de INFRA-1776):

- `estado.py`: `ESTADO_RESTAURAR_HILOS` (paralelismo propio de la restauración en `abrir_copia`; no toca
  `HILOS` ni la subida).
- `estado.py`: `Abridor.fichero` hace `f.flush()` + `os.fdatasync` solo en ficheros con
  `total >= FDATASYNC_MIN` (4 MiB), también por trozo; los pequeños no hacen `fdatasync` por fichero y
  quedan al límite de memoria del init.
- `estado.py`: un único `syncfs` de `HOME` al final de `abrir_copia`, antes de devolver (antes de que el
  llamador escriba la marca de restaurado o el índice).
- `estado.py`: tandas de deltas por bytes comprimidos (`DELTAS_TANDA_BYTES` = 32 MiB, máximo 1.000 objetos y
  mínimo uno, en orden), descarga con `max(8, 4 * HILOS_RESTAURAR)` hilos.
- Chart: `estado-restaurar` y `estado-restaurar-db` con `resources.limits.memory` (512Mi por defecto,
  `daemon.state.restoreResources`) y `estado-restaurar` con `ESTADO_RESTAURAR_HILOS=1`
  (`daemon.state.restoreThreads`). La receta pasa `ESTADO_RESTAURAR_HILOS=1` y 512Mi al init `restaurar`
  del workspace.

Base: `origin/main` 73fef95 (INFRA-1871/#42 aún no está fusionada al escribir esto; cuando se fusione, en
`estado.py` se conservan `HILOS` = `ESTADO_HILOS` y `ESTADO_LIMITE` de #42 y el `syncfs` dentro de
`abrir_copia` va antes de su `marcar_restaurado()`; en `k8s-lib.sh` se conservan sus `ESTADO_HILOS` y
`ESTADO_LIMITE` junto a `ESTADO_RESTAURAR_HILOS`).

## C1 y C2 · tests de estado.py y la subida sin cambios

Comando: `python3 -I tests/test_estado.py` (worktree, 22-12-2026) y `git diff` de `estado.py`.

- `prueba_restaurar_acotado: ok` — `ESTADO_RESTAURAR_HILOS` fija procesos e hilos solo en `abrir_copia`
  (`1` → 1 proceso y 8 hilos de descarga; `2` → 2 y 8; `999` se queda en `HILOS`; `0` → 1). Tandas por
  bytes con deltas declarados `[20, 20, 1, 35, 2]` MiB: `[[d0], [d1, d2], [d3], [d4]]` (el de 35 MiB, mayor
  que el tope, va solo) y orden de aplicación `deltas-0` … `deltas-4` conservado. `hacer_base` sigue
  creando su pool con `HILOS`.
- `prueba_restaurar_fdatasync: ok` — ficheros de 400 B y 2 MiB no hacen `fdatasync`; `justo` (4 MiB, en 2
  trozos) hace 2 llamadas y `grande` (5 MiB, en 3 trozos) hace 3; un único `syncfs` sobre `HOME`, con todos
  los ficheros ya restaurados, antes de devolver; la subida no llama ni a `fdatasync` ni a `syncfs`. Si el
  módulo tiene `marcar_restaurado` (rama INFRA-1871), el test comprueba que el `syncfs` va antes de la marca.
- Resto de `tests/test_estado.py` (incluidas `prueba_incremental`, `prueba_workspace`,
  `prueba_base_nueva`): todas `ok`.
- `git diff chart/orca-pods/files/estado/estado.py`: `HILOS = min(8, ...)` y `subir_parte`/`hacer_base` sin
  cambios.

```
== python3 -I tests/test_estado.py (completo) ==
prueba_ida_y_vuelta: ok (3.8 s)
prueba_incremental: ok (23.7 s)
prueba_dos_escritores: ok (14.8 s)
prueba_lease_ajeno: ok (0.2 s)
prueba_anexado: ok (0.0 s)
prueba_s3_caido: ok (10.3 s)
prueba_lease_en_subida_larga: ok (6.6 s)
prueba_techo: ok (1.4 s)
prueba_base_nueva: ok (20.8 s)
prueba_copia_hostil: ok (1.4 s)
prueba_formato_anterior: ok (1.1 s)
prueba_bases: ok (5.9 s)
prueba_workspace: ok (1.1 s)
prueba_firma_de_ovh: ok (0.7 s)
prueba_restaurar_acotado: ok (0.5 s)
prueba_restaurar_fdatasync: ok (0.9 s)
prueba_chart: ok (0.0 s)
```

(Los `RuntimeError: ... 500` en stderr de `prueba_base_nueva` son su S3 falso provocando el fallo que la
prueba espera; termina `ok`.)

## C3 · chart

Comandos: `helm lint`/`helm template` con `values/orca-atlantic-pods.yaml` de k8s-orca-pocharlies (values de
producción; no se ha tocado ese repo: el default seguro del chart basta), `bash tests/chart-daemon.sh`,
`bash tests/recipe-mac.sh`.

```
== init estado-restaurar y estado-restaurar-db con values de produccion ==
        - name: estado-restaurar
            - name: ESTADO_RESTAURAR_HILOS
              value: "1"
          resources:
            limits:
              memory: 512Mi
          resources:
            limits:
              memory: 512Mi
== grep limits y ESTADO_RESTAURAR_HILOS ==
123:            - name: ESTADO_RESTAURAR_HILOS
127:              memory: 512Mi
191:              memory: 512Mi
1 chart(s) linted, 0 chart(s) failed
```

```
== bash tests/chart-daemon.sh ==
PASS  restaurar: límite de memoria en los dos init
PASS  restaurar: ESTADO_RESTAURAR_HILOS=1 por defecto, solo en estado-restaurar
PASS  restaurar: concurrencia y memoria configurables
PASS  restaurar: sin restoreResources en values, sigue el límite de 512Mi
failures: 0
== bash tests/recipe-mac.sh ==
PASS  INFRA-1899: restaurar de workspace con 1 proceso y límite de 512Mi
failures: 0
== bash -n recetas ==
recetas: ok
```

## C4 y C5 · banco local v2 (NO es la prueba de laboratorio; quedan pendientes)

Banco local en `/tmp` del pod de producción `orca-atlantic-0`, sin clúster y sin restaurar nada real.
**No se ha podido crear un cgroup con 512 MiB sin privilegios**: `/sys/fs/cgroup` es `Read-only file system`
para el usuario `orca` (`mkdir /sys/fs/cgroup/bench1899` → error) y no hay `systemd-run`; el límite
`memory.max` de 512 MiB no se ha aplicado en esta medida. Los datos se sirven con un S3 falso HTTP local.
Se mide `/proc/meminfo` (`Dirty`, `Writeback`) cada 20 ms, el tiempo de `abrir_copia`, el número de
`fdatasync` (espía en `os.fdatasync`, contando en los procesos hijos) y de `syncfs`. Escritura total
(objetos comprimidos + restauraciones): **4,82 GiB**, y los datos se borraron al acabar.

| caso | ejecución | ficheros | tiempo | pico `Dirty` | pico `Writeback` | `fdatasync` | `syncfs` |
| --- | --- | --- | --- | --- | --- | --- | --- |
| A (1,25 GB: 6.000 de 200 KiB + 2 de 8 MiB) | main (`HILOS=8`, sin `fdatasync`) | 6.002 | 2,9 s | 1 671,5 MB | 0,5 MB | 0 | 0 |
| A | nuevo `ESTADO_RESTAURAR_HILOS=1` | 6.002 | 6,9 s | 899,6 MB | 39,8 MB | 2 | 1 |
| B (`800 MB`: 100.000 de 8 KiB) | main (`HILOS=8`, sin `fdatasync`) | 100.000 | 20,9 s | 1 293,7 MB | 78,5 MB | 0 | 0 |
| B | nuevo `ESTADO_RESTAURAR_HILOS=1` | 100.000 | 46,2 s | 327,8 MB | 74,8 MB | 0 | 1 |

Lectura:

- Con 8 procesos y sin `fdatasync` las páginas sucias crecen hasta casi todo lo restaurado (1,67 GB en A,
  1,29 GB en B).
- Con el código nuevo y 1 proceso, A (ficheros de 200 KiB, todos por debajo de 4 MiB) hace `fdatasync` solo
  de los 2 ficheros de 8 MiB (2 llamadas) y acaba con un `syncfs`; B (100.000 de 8 KiB) no hace ningún
  `fdatasync` por fichero y acaba con un `syncfs`. El tiempo de B sube de 20,9 s a 46,2 s en este disco
  local rápido (100.000 ficheros pequeños con un proceso).
- Sin cgroup, el pico de `Dirty` en A sigue en ~900 MB y en B en ~328 MB: es lo que acota el
  `limits.memory: 512Mi` del init (cgroup v2 `memory.max`) en producción, que aquí **no** he podido probar
  (el pod no me deja crear un cgroup). `Dirty` y PSI son del nodo completo y tienen ruido de otras sesiones.
- El medio local es un disco rápido, no md3 (RAID1 de HDD); no sustituye la prueba de C4/C5.

Pendiente para C4/C5: nodo de laboratorio desechable con k3s y containerd, disco limitado a la velocidad de
md3 de sauvage (RAID1 de dos HDD o bloque emulado), copia completa real o del mismo tamaño, límites de
producción (cgroup 512Mi, `ESTADO_RESTAURAR_HILOS=1`, solo grandes con `fdatasync`, `syncfs` final), pod
canario con `local-path` en el mismo disco, guardián de `Dirty`/PSI y marcas UTC + inventario A5 para el
tiempo total de restauración (C5).

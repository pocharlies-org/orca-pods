# INFRA-1899 · Restaurar el estado de Orca no puede tumbar el nodo

Cambio: `ESTADO_RESTAURAR_HILOS` (paralelismo propio de la restauración en `abrir_copia`), `os.fdatasync`
por fichero restaurado en `Abridor.fichero`, y límite de memoria + variable en los init `estado-restaurar` y
`estado-restaurar-db` (y en el init `restaurar` de la receta de workspace).

## C1 y C2 · tests de estado.py y la subida sin cambios

Comando: `python3 -I tests/test_estado.py` (en el worktree, 22-12-2026), y `git diff` de `estado.py`.

- `prueba_restaurar_acotado: ok` — con `ESTADO_RESTAURAR_HILOS=1` `abrir_copia` usa 1 proceso, 4 hilos y
  tandas de deltas de 2 (`[2, 2, 1]` para 5 deltas); con `2`, 2 procesos, 8 hilos y tandas de 4 (`[4, 1]`);
  sin la variable usa `HILOS`; `999` se queda en `HILOS` y `0` en 1. `hacer_base` sigue creando el pool con
  `HILOS` (no cambia la subida).
- `prueba_restaurar_fdatasync: ok` — la subida no llama a `fdatasync`; la restauración lo llama una vez por
  fichero restaurado (`f0..f3`) con su descriptor abierto.
- Resto de `tests/test_estado.py` (incluida `prueba_incremental`, `prueba_workspace`,
  `prueba_base_nueva`): todos `ok`.
- `git diff chart/orca-pods/files/estado/estado.py`: `HILOS = min(8, ...)` y `subir_parte`/`hacer_base` sin
  cambios.

```
== python3 -I tests/test_estado.py (completo) ==
prueba_ida_y_vuelta: ok (2.1 s)
prueba_incremental: ok (18.0 s)
prueba_dos_escritores: ok (14.3 s)
prueba_lease_ajeno: ok (0.1 s)
prueba_anexado: ok (0.0 s)
prueba_s3_caido: ok (8.6 s)
prueba_lease_en_subida_larga: ok (6.5 s)
prueba_techo: ok (1.0 s)
prueba_base_nueva: ok (14.5 s)
prueba_copia_hostil: ok (0.4 s)
prueba_formato_anterior: ok (0.6 s)
prueba_bases: ok (4.2 s)
prueba_workspace: ok (0.4 s)
prueba_firma_de_ovh: ok (0.3 s)
prueba_restaurar_acotado: ok (0.2 s)
prueba_restaurar_fdatasync: ok (0.2 s)
prueba_chart: ok (0.0 s)
```

(Los `RuntimeError: ... 500` que imprime `prueba_base_nueva` en stderr son su S3 falso provocando el fallo
que la prueba espera; la prueba termina `ok`.)

## C3 · chart

Comandos: `helm lint`/`helm template` con `values/orca-atlantic-pods.yaml` de k8s-orca-pocharlies (values de
producción; no se ha tocado ese repo: el default seguro del chart basta), y `bash tests/chart-daemon.sh`,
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

El init `restaurar` de un workspace (`k8s-lib.sh`, `ws_s3_env` + `pod_manifest`) pasa también
`ESTADO_RESTAURAR_HILOS=1` y `limits.memory: 512Mi`. `tests/recipe-mac.sh` en verde (cambio mínimo en
`k8s-lib.sh`, convive con el de INFRA-1871).

## C4 y C5 · banco local (NO es la prueba de laboratorio; quedan pendientes)

Lo que se ha hecho: banco local en `/tmp` (el pod `orca-atlantic-0`, máquina compartida y de producción),
sin clúster, sin restaurar nada real, sin tocar `sauvage` ni `orca-pods-test`. Home de prueba de 2 457 600 000
bytes sin comprimir en 12 000 ficheros de 200 KiB (10 partes base de 256 MiB) + 4 deltas de 5 MiB, contra un
S3 falso HTTP local; se mide `/proc/meminfo` (`Dirty`, `Writeback`) cada 20 ms y el tiempo de `abrir_copia`.
Escritura total en disco: partes comprimidas ~1,2 GiB + home restaurado 2,4 GiB, secuencial y borrado al
acabar (menos de 5 GiB en total). El disco local es rápido y no está limitado a la velocidad de md3 de
sauvage; el medio es emulado/real local, no RAID1 de dos HDD; `Dirty` y PSI son del nodo completo y tienen
ruido de otras sesiones.

| ejecución | tiempo | pico `Dirty` | pico `Writeback` |
| --- | --- | --- | --- |
| main (`HILOS=8`, sin `fdatasync`) | 3,14 s | 2 374,6 MB | 106,2 MB |
| nuevo `ESTADO_RESTAURAR_HILOS=1` + `fdatasync` | 20,46 s | 199,5 MB | 82,2 MB |
| nuevo `ESTADO_RESTAURAR_HILOS=2` + `fdatasync` | 14,61 s | 932,8 MB | 77,6 MB |

Lectura: con 8 procesos el fichero de 2,4 GiB queda entero en páginas sucias (2,37 GiB); con 1 proceso y
`fdatasync` el pico baja a ~200 MB y el tiempo crece ~6,5x en este disco. Con 2 procesos el pico sube a
~933 MB; la medición no permite recomendar 2 sobre un HDD lento: se deja **1** por defecto. PSI de E/S de
esta máquina ya venía con actividad de otras sesiones y no sirve para concluir.

Pendiente para C4/C5 (no se ha hecho aquí): nodo de laboratorio desechable con k3s y containerd, disco
limitado a la velocidad de md3 de sauvage (RAID1 de dos HDD o bloque emulado), copia completa real o del
mismo tamaño, límites de producción (memoria 512Mi del cgroup, `ESTADO_RESTAURAR_HILOS=1`, `fdatasync`),
pod canario con `local-path` en el mismo disco, guardián que aborte si `Dirty` o PSI cruzan el umbral, y
marcas UTC + inventario igual a A5 para dar el tiempo total de restauración (C5).

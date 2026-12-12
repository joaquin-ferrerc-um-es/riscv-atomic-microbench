# riscv-atomic-microbench

Microbenchmark de sumas atómicas con contención en RISC-V. Compara distintas formas de
hacer `x += 1` sobre una posición compartida (AMO, LR/SC, CAS con LR/SC y CAS con
`amocas`), con enteros y con coma flotante, al variar el número de hilos y su colocación.

## Inicio rápido

En una máquina RISC-V con Linux:

```bash
./run_bench.sh
```

Sin argumentos ejecuta **todas las combinaciones**: compila con gcc y clang (los que estén
instalados), recorre de 1 hilo al número de cores, con todas las variantes y dos formas de
colocar los hilos. Los resultados quedan en `output/` y, comprimidos, en `output.zip`.
Conviene empezar por `output/run_summary.txt`.

En una placa de 8 cores (SpacemiT K1) y solo con gcc tarda alrededor de media hora. Para
una prueba rápida:

```bash
MAXT=2 REPS=2 OUTDIR=prueba ./run_bench.sh
```

**Requisitos:** Linux, `bash`, `awk`, gcc o clang, y `zip` o `python3` para comprimir.

## Qué mide

El programa (`histogram_atomic.c`) simula un histograma atómico. Cada hilo, fijado a un
core, hace `OPS` pasadas, y en cada una suma 1 a todos los bins. Por defecto hay un solo
bin, así que todos los hilos compiten por la misma línea de caché: es el caso de máxima
contención.

- Los hilos arrancan a la vez con una barrera. El tiempo medido (ROI) va desde que empieza
  el primero hasta que termina el último.
- El trabajo es **por hilo**: con más hilos se hacen más operaciones en total. Para
  comparar puntos con distinto número de hilos, usa operaciones por segundo.
- Al terminar se comprueba que el valor de cada bin es el esperado.

### Variantes

| Versión | Nombre | Tipo | Cómo suma |
|---|---|---|---|
| 1 | `int_amoadd` | entero | `amoadd.w` |
| 2 | `int_cas_lrsc` | entero | CAS hecho con `lr/sc`; la suma va fuera del bucle `lr/sc` |
| 3 | `int_add_in_lrsc` | entero | suma dentro del bucle `lr/sc` |
| 4 | `float_cas_lrsc` | float | CAS hecho con `lr/sc`; `fadd` fuera del bucle `lr/sc` |
| 5 | `float_fadd_in_lrsc` | float | `fadd` dentro del bucle `lr/sc` |
| 6 | `cc_int_fetch_add` | entero | `__atomic_fetch_add` |
| 7 | `cc_int_cas` | entero | `__atomic_compare_exchange` |
| 8 | `cc_float_cas` | float | `__atomic_compare_exchange` |
| 9 | `int_cas_amocas` | entero | como la 2, pero el CAS es `amocas.w` (Zacas) |
| 10 | `float_cas_amocas` | float | como la 4, pero el CAS es `amocas.w` (Zacas) |

En las versiones 1-5, 9 y 10 la operación atómica está escrita en ensamblador. En las 6-8
la genera el compilador, y sirven para ver qué código produce cada uno.

Dos modificadores añaden un sufijo al nombre:

- **`+wN`** (versión 3): mete N instrucciones enteras dependientes entre el `lr` y el `sc`
  para alargar la ventana de la reserva.
- **`+lrld`** (versiones 2, 4, 9 y 10): el primer load de cada intento se hace con `lr.w`
  en lugar de un load normal. Sirve para estudiar en qué estado de coherencia trae la
  línea el `lr`.

### Zacas (`amocas`)

El script comprueba si la CPU tiene Zacas **ejecutando** un `amocas.w`, sin depender de lo
que anuncie el kernel:

| CPU | Compilador | Qué hace el script |
|---|---|---|
| sin Zacas | cualquiera | Omite las versiones 9 y 10 |
| con Zacas | admite `zacas` en `-march` | Recompila con esa extensión y ejecuta también 9 y 10 |
| con Zacas | no la admite | Ejecuta también 9 y 10, con la instrucción codificada mediante `.insn` |

Las versiones 2 y 4 usan siempre `lr/sc`, así que la comparación directa es 9 frente a 2 y
10 frente a 4.

> Al compilar con Zacas, el compilador suele usar `amocas` también en las versiones 7 y 8.
> `run_summary.txt` indica qué ha generado cada uno. Tenlo en cuenta al comparar esas dos
> versiones entre máquinas o compiladores.

## Parámetros de `run_bench.sh`

Se pasan como variables de entorno, por ejemplo `COUNT=0 PIN=alt ./run_bench.sh`.

| Variable | Defecto | Significado |
|---|---|---|
| `COMPILERS` | `"gcc clang"` | Compiladores. El barrido se repite con cada uno; los que falten se omiten con un aviso |
| `CFLAGS` | `"-O2 -pthread"` | Flags de compilación. Hace falta optimizar (`-O2`) |
| `ZACAS` | `auto` | `auto`: detectar y usar Zacas. `0`: ni comprobarla ni usarla |
| `COMPILER_GEN` | `1` | `1` incluye las versiones 6-8; `0` las omite |
| `MAXT` | número de cores | Máximo de hilos. Si es mayor que el número de cores, se limita a este |
| `REPS` | `10` | Repeticiones de cada punto |
| `OPS` | `32768` | Pasadas por hilo |
| `BINS` | `1` | Bins del histograma. Con más bins baja la contención, aunque caben 16 por línea de 64 bytes |
| `COUNT` | `1` | `1` cuenta reintentos; `0` no los cuenta |
| `PIN` | `"seq alt"` | Colocación de los hilos. El barrido se repite con cada una |
| `WINDOWS` | `"0 8 16 32"` | Ventanas `+wN` de la versión 3. Valores válidos: 0, 1, 2, 4, 8, 16, 32 y 64 |
| `FIRSTLR` | `"0 1"` | Variantes CAS sin (`0`) y con (`1`) `lr` inicial |
| `OUTLIERS` | `iqr` | `iqr` descarta valores atípicos; `none` los usa todos |
| `IQR_K` | `1.5` | Factor K del filtro: se descarta lo que cae fuera de `[Q1 - K·IQR, Q3 + K·IQR]` |
| `MIN_DEV` | `0.02` | Desviación mínima respecto a la mediana para descartar un valor (0.02 = 2 %) |
| `OUTDIR` | `output` | Directorio de salida. El zip se llama `$OUTDIR.zip` |

También se puede cambiar el nombre de los CSV con `CSV`, `SUMMARY_CSV`, `WIDE_CSV`,
`RETRIES_WIDE_CSV` y `RETRIES_OP_WIDE_CSV`.

**Número de hilos.** De 1 en 1 hasta 16 y después en potencias de 2, terminando siempre en
`MAXT`. Con 8 cores: 1 a 8. Con 40: 1 a 16, 32 y 40. Con 64: 1 a 16, 32 y 64.

**Colocación (`PIN`).**

- `seq`: cores 0, 1, 2, 3...
- `alt`: alterna las dos mitades de los cores. Con 8: 0, 4, 1, 5, 2, 6, 3, 7. Si cada
  mitad es un cluster, hay tráfico entre clusters desde el segundo hilo.
- Lista explícita separada por `:`, por ejemplo `PIN=0:2:4:6`.

**Medir tiempos sin el conteo.** Con `COUNT=1` se ejecutan bucles que además cuentan
reintentos. Para tiempos sin esa carga, haz otra pasada:

```bash
COUNT=0 OUTDIR=output_tiempos ./run_bench.sh
```

## Salida

```
output/
  run_summary.txt                    resumen legible de la ejecución
  binaries/histogram_atomic_<cc>     ejecutable de cada compilador
  asm/histogram_atomic_<cc>.s        ensamblador generado
  results/*.csv                      resultados
output.zip                           todo lo anterior, comprimido
```

Al repetir una ejecución se sobrescriben los ficheros con el mismo nombre. Los demás que
hubiera en el directorio se conservan y entran en el zip. Para separar ejecuciones, usa
otro `OUTDIR`.

### `run_summary.txt`

Describe la ejecución sin tener que abrir los CSV:

- **Hardware:** procesador, cores, clusters, frecuencia, memoria, jerarquía de cachés,
  interconexión y extensiones RISC-V relevantes, con cuáles se han usado. Linux no tiene
  una interfaz estándar para describir la interconexión, así que el detalle depende de lo
  que exponga cada placa.
- **Parámetros, compilación y variantes** ejecutadas.
- **Resultados** por compilador y colocación: fallos, tiempo, operaciones por segundo y
  reintentos con 1 hilo y con el máximo, la variante más rápida para cada número de hilos
  y, si hay Zacas, la comparación entre `amocas` y `lr/sc`.

### CSV

El nombre lleva el compilador y, si se prueba más de una colocación, también esta: por
ejemplo, `summary_gcc_alt.csv`.

| Fichero | Contenido |
|---|---|
| `results_*.csv` | Datos crudos: una fila por ejecución, con todos los valores atípicos |
| `summary_*.csv` | Una fila por número de hilos y variante, con estadísticas |
| `summary_wide_*.csv` | Tiempo medio en ms: una fila por número de hilos y una columna por variante. Listo para graficar |
| `summary_retries_wide_*.csv` | Mismo formato, con la mediana de reintentos totales (solo con `COUNT=1`) |
| `summary_retries_op_wide_*.csv` | Mismo formato, con reintentos por operación (solo con `COUNT=1`) |
| `compare_<cc2>_vs_<cc1>*.csv` | Cociente de tiempos entre compiladores (solo si hay más de uno). Menor que 1: `cc2` es más rápido |

Columnas de `results_*.csv`:

| Columna | Significado |
|---|---|
| `version`, `version_name` | Número y nombre de la variante, con sus sufijos |
| `window` | Ventana `+wN` (0 si no se aplica) |
| `pin`, `threads`, `rep` | Colocación, número de hilos y repetición |
| `ops_per_thread`, `bins` | Pasadas por hilo y número de bins |
| `roi_s` | Tiempo de la ejecución, en **segundos** |
| `retries` | Reintentos sumados de todos los hilos (`NA` si no se cuentan) |
| `ok` | 1 si el resultado final es correcto |

Columnas de `summary_*.csv`:

| Columna | Significado |
|---|---|
| `threads`, `version`, `version_name`, `window` | Identifican el punto |
| `n`, `kept` | Repeticiones hechas y repeticiones que quedan tras el filtro |
| `mean_ms`, `std_ms`, `min_ms`, `max_ms` | Estadísticas en **milisegundos**, ya filtradas |
| `median_ms` | Mediana de todas las repeticiones, sin filtrar |
| `retries_median` | Mediana de los reintentos |
| `retries_per_op` | `retries_median / (threads · OPS)` |
| `ok` | 1 si todas las repeticiones dieron un resultado correcto |

### Qué cuenta como reintento

No significa lo mismo en todas las variantes:

- **1 y 6:** siempre 0, porque no hay bucle de reintento.
- **3 y 5:** cada `sc.w` fallido.
- **2 y 4:** cada CAS que encuentra un valor distinto del esperado. Los `sc.w` que fallan
  dentro del CAS se repiten internamente y **no** se cuentan.
- **7 y 8:** cada CAS fallido. Es un CAS débil, así que con `lr/sc` también cuentan los
  fallos del `sc.w`.
- **9 y 10:** cada `amocas` que encuentra un valor distinto del esperado.

Por eso los reintentos de 2 y 4 no son directamente comparables con los de 3 y 5.

## Usar el programa directamente

```bash
gcc -O2 -pthread -o histogram_atomic histogram_atomic.c -lm
./histogram_atomic -t 4 -v 3 -w 8 -r
```

| Opción | Defecto | Significado |
|---|---|---|
| `-t N` | 1 | Número de hilos (máximo 256) |
| `-v N` | 1 | Versión, de 1 a 10 |
| `-n N` | 32768 | Pasadas por hilo |
| `-b N` | 1 | Número de bins |
| `-r` | no | Contar reintentos |
| `-p PIN` | `seq` | Colocación: `seq`, `alt` o una lista como `0:4:1:5` |
| `-w N` | 0 | Versión 3: instrucciones entre `lr` y `sc` (0, 1, 2, 4, 8, 16, 32 o 64) |
| `-l` | no | Versiones 2, 4, 9 y 10: primer load con `lr.w` |
| `-z` | | Solo comprueba si la CPU ejecuta `amocas` |
| `-h` | | Ayuda |

Escribe un resumen legible en stderr y una línea para procesar en stdout:

```
CSV,version,nombre,hilos,ops,bins,ventana,pin,roi_s,reintentos,ok
```

Códigos de salida: `0` correcto, `1` error de uso o de ejecución, `2` resultado final
incorrecto, `3` la CPU no tiene Zacas (con `-z` o las versiones 9 y 10).

## Consejos para medir

- Usa la máquina sin otra carga y, si puedes, con el governor `performance`.
  `run_summary.txt` guarda la carga, el governor y la frecuencia inicial.
- Con mucha contención, las variantes `lr/sc` pueden variar mucho entre repeticiones. Mira
  `std_ms` y `kept` además de la media.
- Con coma flotante, la comprobación del resultado es exacta hasta 2^24 sumas por bin. Por
  encima se admite un error del 0,1 %, y como un `float` deja de poder sumar de 1 en 1 a
  partir de ese valor, el resultado saldrá incorrecto si se supera con claridad.

#!/usr/bin/env bash
# Compila histogram_atomic.c en la placa RISC-V y ejecuta todas las combinaciones
# hilos (hasta MAXT) x configuraciones (versiones 1..10; la v3 admite varias ventanas).
# Sin argumentos ejecuta el barrido completo: los dos compiladores, COUNT=1, los dos
# pinnings (seq y alt), todas las ventanas de WINDOWS y las CAS con y sin lr inicial.
#
# Todo lo generado va a $OUTDIR (defecto: output) y al final se comprime en $OUTDIR.zip:
#   output/binaries   ejecutables              (histogram_atomic_<cc>)
#   output/asm        ensamblador generado     (histogram_atomic_<cc>.s)
#   output/results    CSV
#   output/run_summary.txt   resumen: hardware, compilacion, parametros y resultados
# Los ficheros de una ejecucion anterior con el mismo nombre se sobrescriben; el resto
# se conserva (y entra en el zip). Para separar ejecuciones usa otro OUTDIR.
#
# Imprime tablas y genera tres CSV:
#   - $CSV          : una fila por ejecucion (datos crudos, con todos los outliers)
#   - $SUMMARY_CSV  : una fila por (hilos, configuracion) con media filtrada, mediana...
#   - $WIDE_CSV     : mean_ms en formato ancho (cores x configuraciones), listo para graficar
#   Con COUNT=1 ademas:
#   - $RETRIES_WIDE_CSV    : mediana de reintentos totales, formato ancho
#   - $RETRIES_OP_WIDE_CSV : reintentos por operacion (reintentos / (hilos*OPS)), formato ancho
#
# Variables de entorno opcionales:
#   OUTDIR      directorio de salida       (defecto: output)
#   COMPILERS   compiladores a probar      (defecto: "gcc clang")
#                 el barrido completo se hace con CADA compilador (los que no esten
#                 instalados se saltan con un aviso). Cada uno genera sus CSV con el
#                 sufijo _<compilador> (results_gcc.csv, summary_clang.csv...) y al final
#                 se genera compare_<cc2>_vs_<cc1>.csv con el cociente de tiempos.
#   ZACAS       auto | 0                   (defecto: auto)
#                 auto = si la CPU ejecuta amocas (se comprueba ejecutandola), se compila
#                 con zacas en -march cuando el compilador lo admite y se anaden las
#                 versiones 9 y 10 (CAS con amocas) a las de CAS con lr/sc (2 y 4).
#                 Ojo: en ese caso los CAS de las versiones 7 y 8 tambien suelen pasar a
#                 amocas (run_summary.txt dice que genera cada compilador).
#                 0 = no comprobar ni usar Zacas.
#   COMPILER_GEN 1 = incluir las versiones 6-8 (defecto: 1), escritas en C con builtins
#                 (__atomic_*) para que el compilador genere el atomico: 6 fetch_add,
#                 7 CAS entero, 8 CAS float. Las versiones 1-5 usan asm inline, asi que
#                 el compilador solo afecta al codigo que las rodea; las 6-8 son las que
#                 realmente muestran diferencias de generacion de codigo. 0 = solo 1-5.
#   CFLAGS      flags de compilacion       (defecto: -O2 -pthread)   [hace falta -O2]
#   MAXT        maximo de hilos            (defecto: numero de cores)
#                 de 1 en 1 hasta 16 y luego potencias de 2 hasta MAXT, que siempre se
#                 incluye. Ej. con 64 cores: 1..16 32 64; con 40: 1..16 32 40
#   REPS        repeticiones               (defecto: 10)
#   OPS         operaciones por hilo       (defecto: 32768)
#   BINS        bins del histograma        (defecto: 1)
#   COUNT       1 = contar reintentos (-r) (defecto: 1)
#   PIN         pinning: seq | alt | lista (defecto: "seq alt")   ej. PIN=0:4:1:5:2:6:3:7
#                 se pueden dar VARIOS separados por espacios: PIN="seq alt". Se ejecuta
#                 el barrido completo para cada uno y cada pinning genera sus propios CSV
#                 con el sufijo _<pin> (los ':' pasan a '-'), p.ej. results_alt.csv
#   WINDOWS     ventanas para la v3        (defecto: "0 8 16 32")
#                 cada valor N>0 mete N instrucciones enteras entre lr y sc y
#                 aparece como una columna extra "int_add_in_lrsc+wN"
#   FIRSTLR     para las versiones CAS (2, 4, 9, 10) (defecto: "0 1")
#                 1 = el primer load de cada intento se hace con lr.w (opcion -l);
#                 con "0 1" se ejecutan ambas variantes y la lr aparece como columna
#                 extra "...+lrld"
#   OUTLIERS    iqr | none                 (defecto: iqr)
#                 iqr  = descarta valores fuera de [Q1 - K*IQR, Q3 + K*IQR]
#                        (solo si hay >= 4 repeticiones)
#   IQR_K       factor K del filtro IQR    (defecto: 1.5)
#   MIN_DEV     desviacion minima respecto a la mediana para considerar outlier
#               (fraccion; defecto: 0.02 = 2%). Evita descartar valores casi iguales
#               cuando la dispersion es diminuta. 0 = sin minimo.
#   CSV, SUMMARY_CSV, WIDE_CSV, RETRIES_WIDE_CSV, RETRIES_OP_WIDE_CSV   ficheros de salida
#               (un nombre sin directorio se guarda en $OUTDIR/results)
#
# Nota: con COUNT=1 el programa ejecuta la variante con conteo; para medir tiempos
# "limpios" usa COUNT=0.

set -uo pipefail
cd "$(dirname "$0")" || exit 1
SELF=$PWD/$(basename "$0")
SRC=histogram_atomic.c

COMPILERS=${COMPILERS:-"gcc clang"}
COMPILER_GEN=${COMPILER_GEN:-1}
ZACAS=${ZACAS:-auto}
CFLAGS=${CFLAGS:-"-O2 -pthread"}
MAXT=${MAXT:-$(nproc)}
REPS=${REPS:-10}
OPS=${OPS:-32768}
BINS=${BINS:-1}
COUNT=${COUNT:-1}
PIN=${PIN:-"seq alt"}
WINDOWS=${WINDOWS:-"0 8 16 32"}
FIRSTLR=${FIRSTLR:-"0 1"}
OUTLIERS=${OUTLIERS:-iqr}
IQR_K=${IQR_K:-1.5}
MIN_DEV=${MIN_DEV:-0.02}
CSV=${CSV:-results.csv}
SUMMARY_CSV=${SUMMARY_CSV:-summary.csv}
WIDE_CSV=${WIDE_CSV:-summary_wide.csv}
RETRIES_WIDE_CSV=${RETRIES_WIDE_CSV:-summary_retries_wide.csv}
RETRIES_OP_WIDE_CSV=${RETRIES_OP_WIDE_CSV:-summary_retries_op_wide.csv}

# --- directorios de salida ------------------------------------------------------------
OUTDIR=${OUTDIR:-output}
OUTDIR=${OUTDIR%/}
BINDIR=$OUTDIR/binaries
ASMDIR=$OUTDIR/asm
RESDIR=$OUTDIR/results
mkdir -p "$BINDIR" "$ASMDIR" "$RESDIR" || exit 1
for var in CSV SUMMARY_CSV WIDE_CSV RETRIES_WIDE_CSV RETRIES_OP_WIDE_CSV; do
    [[ "${!var}" == */* ]] || printf -v "$var" '%s' "$RESDIR/${!var}"
done

# Comprime $OUTDIR en $OUTDIR.zip (con python3 si no hay zip instalado)
make_zip() {
    local parent name
    parent=$(dirname "$OUTDIR"); name=$(basename "$OUTDIR")
    (
        cd "$parent" || exit 1
        rm -f "$name.zip"      # zip anadiria al fichero existente
        if command -v zip >/dev/null 2>&1; then zip -qr "$name.zip" "$name"
        else python3 -m zipfile -c "$name.zip" "$name"; fi
    ) || { echo "Error: no se ha podido crear $OUTDIR.zip" >&2; return 1; }
    echo
    echo ">> Todo comprimido en: $OUTDIR.zip"
}

# --- compilacion y deteccion de Zacas (amocas) ----------------------------------------

# -march que ya usa el compilador (con CFLAGS), reconstruido a partir de las macros
# __riscv_<ext>, cuyo valor es la version de la extension (>= 1000).
current_march() {
    # shellcheck disable=SC2086
    $CC $CFLAGS -dM -E -x c /dev/null 2>/dev/null | awk '
        $2 == "__riscv_xlen" { xlen = $3 }
        $2 ~ /^__riscv_[a-z0-9]+$/ && $3 + 0 >= 1000 { e = substr($2, 9)
            if (length(e) == 1) one[e] = 1; else rest = rest "_" e }
        END {
            if (!xlen) exit 1
            m = split("e i m a f d q c b v h", o, " ")
            s = "rv" xlen
            for (k = 1; k <= m; k++) if (o[k] in one) s = s o[k]
            print s rest
        }'
}

has_zacas_macro() {   # $@ = flags; cierto si el compilador genera codigo para Zacas
    $CC "$@" -dM -E -x c /dev/null 2>/dev/null | grep -q '__riscv_zacas '
}

# Compila con $CC. Si la CPU ejecuta amocas, intenta recompilar anadiendo zacas al -march.
# Deja el resultado en BIN, FLAGS_USED, ZACAS_RUN (1 = evaluar v9/v10), ZACAS_NOTE y
# CC_CAS (que instruccion genera el compilador para los CAS de v7/v8).
build() {
    local asm march try base
    BIN=$BINDIR/histogram_atomic_$CCNAME
    asm=$ASMDIR/histogram_atomic_$CCNAME.s
    FLAGS_USED=$CFLAGS
    ZACAS_RUN=0

    echo ">> Compilando: $CC $FLAGS_USED -o $BIN $SRC -lm"
    # shellcheck disable=SC2086
    $CC $FLAGS_USED -o "$BIN" "$SRC" -lm || { echo "Error de compilacion" >&2; return 1; }

    if [[ "$ZACAS" == "0" ]]; then
        ZACAS_NOTE="no se evalua amocas (ZACAS=0)"
    elif ! "$BIN" -z >/dev/null 2>&1; then
        ZACAS_NOTE="la CPU no ejecuta amocas: se omiten las versiones 9 y 10"
    else
        ZACAS_RUN=1
        # shellcheck disable=SC2086
        if has_zacas_macro $CFLAGS; then
            ZACAS_NOTE="la CPU ejecuta amocas y el -march del compilador ya incluye zacas"
        else
            ZACAS_NOTE="la CPU ejecuta amocas, pero $CCNAME no admite zacas en -march: v9/v10 usan la instruccion codificada con .insn"
            base=$(current_march)
            for march in "${base:+-march=${base}_zacas}" "-march=rv64gc_zacas" \
                         "${base:+-menable-experimental-extensions -march=${base}_zacas1p0}"; do
                [[ -n "$march" ]] || continue
                try="$CFLAGS $march"
                # shellcheck disable=SC2086
                if has_zacas_macro $try && $CC $try -o "$BIN.tmp" "$SRC" -lm 2>/dev/null \
                   && "$BIN.tmp" -z >/dev/null 2>&1; then
                    mv -f "$BIN.tmp" "$BIN"
                    FLAGS_USED=$try
                    ZACAS_NOTE="la CPU ejecuta amocas; recompilado con zacas en -march"
                    echo ">> Recompilado: $CC $FLAGS_USED -o $BIN $SRC -lm"
                    break
                fi
            done
            rm -f "$BIN.tmp"
        fi
    fi
    echo ">> Zacas: $ZACAS_NOTE"

    # shellcheck disable=SC2086
    $CC $FLAGS_USED -S -o "$asm" "$SRC" 2>/dev/null || true
    # shellcheck disable=SC2086
    if echo 'int f(int *p, int *e, int d) { return __atomic_compare_exchange_n(p, e, d, 1, 5, 0); }' \
        | $CC $FLAGS_USED -S -o - -x c - 2>/dev/null | grep -q 'amocas'; then CC_CAS="amocas"
    else CC_CAS="lr/sc"; fi
}

# --- resumen de la ejecucion (run_summary.txt) ----------------------------------------

rd() { [[ -r "$1" ]] && tr '\0' ' ' < "$1" 2>/dev/null | sed 's/ *$//'; }
cpuinfo() { awk -F'[ \t]*:[ \t]*' -v k="$1" '$1 == k { print $2; exit }' /proc/cpuinfo; }
item() { [[ -n "$2" ]] && printf '  %-26s %s\n' "$1:" "$2"; return 0; }

# "valor (CPUs a b c)" por cada valor distinto de un fichero de /sys/.../cpuN/
per_cpu() {
    local c
    for c in /sys/devices/system/cpu/cpu[0-9]*; do
        [[ -r "$c/$1" ]] && echo "${c##*cpu} $(cat "$c/$1" 2>/dev/null)"
    done | sort -n | awk '{ v = $2; if (!(v in s)) o[++n] = v; s[v] = s[v] " " $1 }
        END { for (i = 1; i <= n; i++) printf "%s%s", (i > 1 ? "; " : ""), (n > 1 ? o[i] " (CPUs" s[o[i]] ")" : o[i]) }'
}

# CPUs que comparten con la CPU $1 la cache de mayor nivel
llc_group() {
    local i best=0 l g=""
    for i in /sys/devices/system/cpu/cpu"$1"/cache/index*; do
        l=$(rd "$i/level"); [[ -n "$l" ]] || continue
        (( l >= best )) && { best=$l; g="L$l [$(rd "$i/shared_cpu_list")]"; }
    done
    echo "$g"
}

# Orden de CPUs de un pinning (mismo criterio que build_pin en el programa)
pin_order() {
    local n h i out=()
    n=$(getconf _NPROCESSORS_ONLN); h=$(( n / 2 ))
    case "$1" in
        seq) for (( i = 0; i < n; i++ )); do out+=("$i"); done ;;
        alt) for (( i = 0; i < n - h; i++ )); do
                 (( i < h )) && out+=("$i"); out+=($(( h + i )))
             done ;;
        *)   IFS=: read -r -a out <<< "$1" ;;
    esac
    echo "${out[*]}"
}

has_ext() {   # $1 = extension en minusculas, segun la cadena isa de /proc/cpuinfo
    local first=${ISA%%_*}
    first=${first#rv32}; first=${first#rv64}; first=${first/g/imafd}
    case "$1" in
        ?) [[ "$first" == *"$1"* ]] ;;
        zaamo|zalrsc) [[ "$first" == *a* || "_${ISA}_" == *"_$1_"* ]] ;;
        *) [[ "_${ISA}_" == *"_$1_"* ]] ;;
    esac
}

ext_row() {   # extension, descripcion, uso en esta ejecucion
    local st="no"
    if [[ -z "$ISA" ]]; then st="?"; elif has_ext "$1"; then st="si"; fi
    printf '  %-9s %-5s %-48s %s\n' "$1" "$st" "$2" "$3"
}

hw_info() {
    local ncpu c i f v hits node
    ncpu=$(getconf _NPROCESSORS_ONLN)
    echo "HARDWARE"
    echo "--------"
    item "Placa" "$(rd /proc/device-tree/model)"
    item "SoC (device tree)" "$(rd /proc/device-tree/compatible)"
    item "Procesador" "$(cpuinfo 'model name')"
    item "Microarquitectura" "$(cpuinfo uarch)"
    item "mvendorid/marchid/mimpid" "$(cpuinfo mvendorid)${MARCHID:+ / $MARCHID / $(cpuinfo mimpid)}"
    item "Arquitectura" "$(uname -m)"
    item "MMU" "$(cpuinfo mmu)"
    item "Cores online" "$ncpu (utilizables por el benchmark: $(nproc))"
    item "Sockets (id)" "$(per_cpu topology/physical_package_id)"
    item "Clusters (id)" "$(per_cpu topology/cluster_id | grep -vxE -- '-1|65535')"
    item "Hilos hardware por core" "$(per_cpu topology/thread_siblings_list | awk -v n="$ncpu" '
        { g = gsub(/CPUs/, "&"); if (g == 0) g = 1; printf "%g", n / g }')"
    item "Frecuencia max. (kHz)" "$(per_cpu cpufreq/cpuinfo_max_freq)"
    item "Frecuencia inicial (kHz)" "$START_FREQ"
    item "Governor" "$(per_cpu cpufreq/scaling_governor)"
    item "Memoria" "$(awk '/^MemTotal/ { printf "%.1f GiB", $2 / 1048576 }' /proc/meminfo)"
    item "Sistema" "$( (. /etc/os-release && echo "$PRETTY_NAME") 2>/dev/null), kernel $(uname -r)"

    echo
    echo "  Jerarquia de caches"
    if compgen -G '/sys/devices/system/cpu/cpu0/cache/index*' >/dev/null; then
        printf '    %-5s %-12s %-10s %-6s %-8s %-7s %-6s %s\n' Nivel Tipo Tamano Vias Conjuntos Linea Copias "Compartida por (CPUs)"
        for c in /sys/devices/system/cpu/cpu[0-9]*; do
            for i in "$c"/cache/index*; do
                [[ -r "$i/level" ]] || continue
                echo "L$(rd "$i/level")|$(rd "$i/type")|$(rd "$i/size")|$(rd "$i/ways_of_associativity")|$(rd "$i/number_of_sets")|$(rd "$i/coherency_line_size")|$(rd "$i/shared_cpu_list")"
            done
        done | sort -uV | awk -F'|' '
            { k = $1 "|" $2 "|" $3 "|" $4 "|" $5 "|" $6
              if (!(k in n)) o[++m] = k
              n[k]++; s[k] = s[k] " [" $7 "]" }
            END { for (j = 1; j <= m; j++) { split(o[j], a, "|")
                  printf "    %-5s %-12s %-10s %-6s %-8s  %-7s %-6d%s\n", a[1], a[2], a[3], a[4], a[5], a[6], n[o[j]], s[o[j]] } }'
    else
        echo "    (el kernel no la expone en /sys)"
    fi

    echo
    echo "  Interconexion"
    echo "    Grupos de cores que comparten la cache de ultimo nivel visible:"
    v=$(for c in /sys/devices/system/cpu/cpu[0-9]*; do llc_group "${c##*cpu}"; done | sort -uV | sed '/^$/d')
    echo "${v:-(desconocido)}" | sed 's/^/      /'
    (( $(grep -c . <<< "$v") > 1 )) && \
        echo "    Entre cores de grupos distintos la linea viaja por la interconexion del chip."
    hits=0
    for node in /sys/devices/system/node/node[0-9]*; do
        [[ -d "$node" ]] || continue
        hits=1
        echo "    NUMA ${node##*/}: CPUs $(rd "$node/cpulist"), distancias: $(rd "$node/distance")"
    done
    (( hits )) || echo "    NUMA: el kernel no define nodos (memoria uniforme)"
    # pistas del device tree: no hay una interfaz estandar que describa el bus coherente
    hits=0
    if [[ -d /proc/device-tree ]]; then
        while read -r v; do
            hits=1; echo "    Device tree, dispositivo: $v"
        done < <(find /proc/device-tree/ -name compatible -exec cat {} + 2>/dev/null | tr '\0' '\n' \
                 | sort -u | grep -iE '(^|[,_-])(cci|ccn|cmn|dsu|noc)([-_0-9]|$)|coheren|tilelink|ccache')
        f=$(find /proc/device-tree/cpus/ -name 'cci-hz' 2>/dev/null | head -1)
        if [[ -n "$f" ]]; then
            hits=1
            v=$(od -An -v -tx1 "$f" | tr -d ' \n')
            echo "    Device tree, interconexion coherente (CCI) a $(( 16#$v / 1000000 )) MHz (cci-hz)"
        fi
    fi
    (( hits )) || echo "    El sistema no da mas detalles (tipo, topologia o frecuencia del bus)."

    echo
    echo "  Extensiones RISC-V"
    item "isa (/proc/cpuinfo)" "${ISA:-no disponible}"
    echo
    printf '  %-9s %-5s %-48s %s\n' Ext. CPU Descripcion "Uso en esta ejecucion"
    ext_row zaamo   "amoadd.w y demas AMO (incluida en A)"  "v1; v6 si el compilador la elige"
    ext_row zalrsc  "lr.w / sc.w (incluida en A)"           "v2-v5 y lr inicial (+lrld)"
    ext_row zacas   "amocas: CAS en una instruccion"        "$([[ $ANY_ZACAS == 1 ]] && echo "v9, v10" || echo "no usada")"
    ext_row f       "coma flotante simple (fadd.s)"         "v4, v5, v8$([[ $ANY_ZACAS == 1 ]] && echo ", v10")"
    ext_row zabha   "AMO de 8 y 16 bits"                    "no usada"
    ext_row zawrs   "espera sobre una reserva (wrs.nto)"    "no usada"
    ext_row zicbop  "prefetch de lineas (prefetch.w)"       "no usada"
    ext_row ziccrse "garantia de progreso de lr/sc"         "informativa"
    ext_row ztso    "modelo de memoria TSO"                 "informativa"
    echo "  CPU = lo que anuncia el kernel (un kernel antiguo puede omitir extensiones)."
    echo "  Zacas se comprueba ademas ejecutando amocas: $([[ $HW_ZACAS == 1 ]] && echo "FUNCIONA en esta CPU" || { [[ $HW_ZACAS == 0 ]] && echo "NO disponible en esta CPU" || echo "no comprobado (ZACAS=0)"; })"
}

write_summary() {
    local end
    end=$(date '+%Y-%m-%d %H:%M:%S %Z')
    ISA=$(cpuinfo isa); MARCHID=$(cpuinfo marchid)
    {
        echo "RESUMEN DE LA EJECUCION - riscv-atomic-microbench"
        echo "================================================="
        item "Maquina" "$(uname -n)"
        item "Inicio" "$START_DATE"
        item "Fin" "$end"
        item "Duracion" "$(( SECONDS / 60 )) min $(( SECONDS % 60 )) s"
        item "Carga (1/5/15 min)" "$START_LOAD al inicio, $(cut -d' ' -f1-3 /proc/loadavg) al final"
        item "Version del codigo" "$(git describe --always --dirty 2>/dev/null)"
        echo
        hw_info
        echo
        echo "PARAMETROS"
        echo "----------"
        item "COMPILERS" "$COMPILERS"
        item "CFLAGS" "$CFLAGS"
        item "ZACAS" "$ZACAS"
        item "COMPILER_GEN" "$COMPILER_GEN"
        item "MAXT" "$MAXT"
        item "REPS" "$REPS repeticiones por punto"
        item "OPS" "$OPS pasadas por hilo"
        item "BINS" "$BINS"
        item "COUNT" "$COUNT $([[ "$COUNT" == 1 ]] && echo "(se cuentan reintentos; los tiempos incluyen ese conteo)" || echo "(sin contar reintentos)")"
        item "PIN" "$PIN"
        item "WINDOWS" "$WINDOWS"
        item "FIRSTLR" "$FIRSTLR"
        item "OUTLIERS" "$OUTLIERS (IQR_K=$IQR_K, MIN_DEV=$MIN_DEV)"
        echo
        echo "COMPILACION"
        echo "-----------"
        cat "$BENCH_TMP/builds"
        echo
        echo "VARIANTES"
        echo "---------"
        echo "  V1  int_amoadd          entera, amoadd.w"
        echo "  V2  int_cas_lrsc        entera, CAS con lr/sc"
        echo "  V3  int_add_in_lrsc     entera, suma dentro de lr/sc (+wN: N instrucciones extra)"
        echo "  V4  float_cas_lrsc      float,  CAS con lr/sc"
        echo "  V5  float_fadd_in_lrsc  float,  fadd dentro de lr/sc"
        if [[ "$COMPILER_GEN" == "1" ]]; then
            echo "  V6  cc_int_fetch_add    entera, __atomic_fetch_add"
            echo "  V7  cc_int_cas          entera, __atomic_compare_exchange"
            echo "  V8  cc_float_cas        float,  __atomic_compare_exchange"
        fi
        if [[ $ANY_ZACAS == 1 ]]; then
            echo "  V9  int_cas_amocas      entera, CAS con amocas.w"
            echo "  V10 float_cas_amocas    float,  CAS con amocas.w"
        else
            echo "  V9 y V10 (CAS con amocas.w) NO se han ejecutado."
        fi
        echo "  Sufijo +lrld: el primer load de cada intento CAS se hace con lr.w"
        echo
        echo "RESULTADOS"
        echo "----------"
        cat "$BENCH_TMP/runs"
        echo "FICHEROS GENERADOS EN ESTA EJECUCION"
        echo "------------------------------------"
        echo "  $OUTDIR/run_summary.txt"
        find "$BINDIR" "$ASMDIR" "$RESDIR" -type f -newer "$BENCH_TMP/start" | sort | sed 's/^/  /'
    } > "$OUTDIR/run_summary.txt"
    echo
    echo ">> Resumen de la ejecucion: $OUTDIR/run_summary.txt"
}

# Anade a run_summary.txt los resultados de un barrido (un compilador y un pinning)
run_section() {
    local order cpu t k=0 groups="" prev=0 g
    local -A seen=()
    read -r -a order <<< "$(pin_order "$PIN")"
    echo "[$CCNAME, pin=$PIN]"
    item "Hilos" "${THREADS[*]}"
    item "Orden de CPUs" "${order[*]}"
    for t in "${THREADS[@]}"; do
        for (( ; k < t && k < ${#order[@]}; k++ )); do
            cpu=${order[k]}; g=$(llc_group "$cpu"); seen["${g:-?}"]=1
        done
        (( ${#seen[@]} != prev )) && groups+="${groups:+, }${#seen[@]} desde $t hilo(s)"
        prev=${#seen[@]}
    done
    item "Grupos de cache ocupados" "$groups"
    item "Configuraciones" "${#CFGS[@]}"
    item "Ejecuciones" "$total en $(( SECONDS / 60 )) min $(( SECONDS % 60 )) s; fallidas: $nfail; con resultado incorrecto: $(awk -F, 'FNR > 1 && $11 != 1' "$CSV" | wc -l)"
    awk -F, -v ops="$OPS" -v nb="$BINS" '
    FNR == 1 { next }
    {
        if (!($3 in seen)) { seen[$3] = 1; name[++nc] = $3; ver[$3] = $2 }
        if (!($1 in st)) { st[$1] = 1; T[++nt] = $1 }
        m[$1, $3] = $7; r[$1, $3] = $13; out += $5 - $6
    }
    function isfloat(v) { return v == 4 || v == 5 || v == 8 || v == 10 }
    function cell(t, nm) {
        if (!((t, nm) in m)) return sprintf("%10s %9s %9s", "-", "-", "-")
        return sprintf("%10.3f %9.2f %9s", m[t, nm], t * ops * nb / m[t, nm] / 1000, r[t, nm] == "" ? "-" : sprintf("%.3f", r[t, nm]))
    }
    function best(t, fl,    c, b) {
        b = ""
        for (c = 1; c <= nc; c++)
            if (isfloat(ver[name[c]]) == fl && ((t, name[c]) in m) && (b == "" || m[t, name[c]] < m[t, b])) b = name[c]
        return b == "" ? "-" : sprintf("%s (%.3f ms)", b, m[t, b])
    }
    function ratio(t, a, b) { return (((t, a) in m) && ((t, b) in m) && m[t, b] > 0) ? sprintf("%.3f", m[t, a] / m[t, b]) : "-" }
    END {
        printf "  %-26s %d\n", "Outliers descartados:", out
        if (!nt) exit
        tm = T[nt]
        printf "\n  %-28s | %-30s", "", "1 hilo"
        if (tm > 1) printf " | %s hilos", tm
        printf "\n  %-28s | %10s %9s %9s", "Variante", "ms", "Mops/s", "reint/op"
        if (tm > 1) printf " | %10s %9s %9s", "ms", "Mops/s", "reint/op"
        printf "\n"
        for (c = 1; c <= nc; c++) {
            printf "  %-28s | %s", "V" ver[name[c]] " " name[c], cell(1, name[c])
            if (tm > 1) printf " | %s", cell(tm, name[c])
            printf "\n"
        }
        printf "\n  Variante mas rapida por numero de hilos\n  %-6s %-38s %s\n", "Hilos", "Entera", "Float"
        for (i = 1; i <= nt; i++) printf "  %-6s %-38s %s\n", T[i], best(T[i], 0), best(T[i], 1)
        if ("int_cas_amocas" in seen) {
            printf "\n  CAS: tiempo amocas / tiempo lr/sc (<1 = amocas mas rapido)\n  %-6s %-14s %s\n", "Hilos", "Entera (V9/V2)", "Float (V10/V4)"
            for (i = 1; i <= nt; i++) printf "  %-6s %-14s %s\n", T[i], ratio(T[i], "int_cas_amocas", "int_cas_lrsc"), ratio(T[i], "float_cas_amocas", "float_cas_lrsc")
        }
        printf "\n"
    }' "$SUMMARY_CSV"
}

# --- varios compiladores: una ejecucion completa por cada uno ------------------------
if [[ -z "${_BENCH_CHILD:-}" ]]; then
    AVAIL=()
    for c in $COMPILERS; do
        if command -v "$c" >/dev/null 2>&1; then AVAIL+=("$c")
        else echo "Aviso: compilador '$c' no encontrado, se omite" >&2; fi
    done
    (( ${#AVAIL[@]} )) || { echo "Error: no hay ningun compilador disponible ($COMPILERS)" >&2; exit 1; }
    BENCH_TMP=$(mktemp -d); trap 'rm -rf "$BENCH_TMP"' EXIT
    touch "$BENCH_TMP/start"
    START_DATE=$(date '+%Y-%m-%d %H:%M:%S %Z')
    START_LOAD=$(cut -d' ' -f1-3 /proc/loadavg)
    START_FREQ=$(per_cpu cpufreq/scaling_cur_freq)
    ANY_ZACAS=0; HW_ZACAS=""
    for c in "${AVAIL[@]}"; do
        cn=${c##*/}
        echo
        echo "################ COMPILADOR: $c ($($c --version 2>&1 | head -1)) ################"
        CC=$c CCNAME=$cn
        build || exit 1
        [[ "$ZACAS" == "0" ]] || HW_ZACAS=$ZACAS_RUN
        [[ $ZACAS_RUN == 1 ]] && ANY_ZACAS=1
        {
            echo "  [$cn] $($c --version 2>&1 | head -1)"
            item "  Orden" "$c $FLAGS_USED -o $BIN $SRC -lm"
            item "  Zacas" "$ZACAS_NOTE"
            [[ "$COMPILER_GEN" == "1" ]] && item "  CAS de v7/v8 (builtins)" "el compilador genera $CC_CAS"
        } >> "$BENCH_TMP/builds"
        _BENCH_CHILD=1 CC="$c" CCNAME="$cn" BIN="$BIN" ZACAS_RUN="$ZACAS_RUN" BENCH_TMP="$BENCH_TMP" \
        CSV="${CSV%.csv}_$cn.csv" \
        SUMMARY_CSV="${SUMMARY_CSV%.csv}_$cn.csv" \
        WIDE_CSV="${WIDE_CSV%.csv}_$cn.csv" \
        RETRIES_WIDE_CSV="${RETRIES_WIDE_CSV%.csv}_$cn.csv" \
        RETRIES_OP_WIDE_CSV="${RETRIES_OP_WIDE_CSV%.csv}_$cn.csv" \
        bash "$SELF" || exit 1
    done

    # ---- comparacion entre compiladores (cociente de ms medios: otro / primero)
    if (( ${#AVAIL[@]} > 1 )); then
        base=${AVAIL[0]##*/}
        read -r -a PINS0 <<< "$PIN"
        for P in "${PINS0[@]}"; do
            tag=""; (( ${#PINS0[@]} > 1 )) && tag="_${P//:/-}"
            for c in "${AVAIL[@]:1}"; do
                cn=${c##*/}
                f1="${SUMMARY_CSV%.csv}_$base$tag.csv"
                f2="${SUMMARY_CSV%.csv}_$cn$tag.csv"
                out="$RESDIR/compare_${cn}_vs_${base}$tag.csv"
                [[ -s "$f1" && -s "$f2" ]] || continue
                awk -F',' -v a="$base" -v b="$cn" -v out="$out" -v pin="$P" '
                FNR == 1 { next }
                FILENAME == ARGV[1] { m1[$1 SUBSEP $3] = $7; ver[$3] = $2; if (!($3 in seen)) { seen[$3] = 1; order[++nc] = $3 }
                                      if (!($1 in seent)) { seent[$1] = 1; T[++nt] = $1 }; next }
                { m2[$1 SUBSEP $3] = $7 }
                END {
                    print "threads,version,version_name,mean_ms_" a ",mean_ms_" b ",ratio_" b "_over_" a > out
                    for (ti = 1; ti <= nt; ti++)
                        for (c = 1; c <= nc; c++) {
                            t = T[ti]; k = t SUBSEP order[c]
                            if ((k in m1) && (k in m2) && m1[k] > 0)
                                printf "%d,%d,%s,%.6f,%.6f,%.4f\n", t, ver[order[c]], order[c], m1[k], m2[k], m2[k] / m1[k] > out
                        }
                    printf "\nCociente de tiempo medio %s / %s  (pin=%s; <1 = %s mas rapido, >1 = mas lento)\n", b, a, pin, b
                    printf "%-6s", "Hilos"
                    for (c = 1; c <= nc; c++) printf " | %-24s", substr("V" ver[order[c]] " " order[c], 1, 24)
                    printf "\n"
                    for (ti = 1; ti <= nt; ti++) {
                        t = T[ti]
                        printf "%-6d", t
                        for (c = 1; c <= nc; c++) {
                            k = t SUBSEP order[c]
                            if ((k in m1) && (k in m2) && m1[k] > 0) printf " | %-24.3f", m2[k] / m1[k]
                            else printf " | %-24s", "-"
                        }
                        printf "\n"
                    }
                }' "$f1" "$f2"
                echo ">> Comparacion: $out"
            done
        done
    fi
    write_summary
    make_zip || exit 1
    exit 0
fi

# --- varios pinnings: una ejecucion completa por cada uno, con CSV propios ---------
read -r -a PINS <<< "$PIN"
if (( ${#PINS[@]} > 1 )); then
    for P in "${PINS[@]}"; do
        tag=${P//:/-}
        echo
        echo "################ PIN=$P ################"
        PIN="$P" \
        CSV="${CSV%.csv}_$tag.csv" \
        SUMMARY_CSV="${SUMMARY_CSV%.csv}_$tag.csv" \
        WIDE_CSV="${WIDE_CSV%.csv}_$tag.csv" \
        RETRIES_WIDE_CSV="${RETRIES_WIDE_CSV%.csv}_$tag.csv" \
        RETRIES_OP_WIDE_CSV="${RETRIES_OP_WIDE_CSV%.csv}_$tag.csv" \
        bash "$SELF" || exit 1
    done
    exit 0
fi

RFLAG=""; [[ "$COUNT" == "1" ]] && RFLAG="-r"

NCPU=$(nproc)
if (( MAXT > NCPU )); then
    echo "Aviso: MAXT=$MAXT > $NCPU cores online, se limita a $NCPU"
    MAXT=$NCPU
fi

# Hilos a probar: de 1 en 1 hasta 16, despues potencias de 2 y, por ultimo, MAXT
THREADS=()
for (( t = 1; t <= MAXT && t <= 16; t++ )); do THREADS+=("$t"); done
for (( t = 32; t < MAXT; t *= 2 )); do THREADS+=("$t"); done
(( MAXT > 16 )) && THREADS+=("$MAXT")

# Configuraciones "version:ventana:firstlr". Solo la v3 recorre WINDOWS y solo las
# CAS (v2, v4, v9 y v10) recorren FIRSTLR.
CFGS=()
VERS="1 2 3 4 5"; [[ "$COMPILER_GEN" == "1" ]] && VERS="$VERS 6 7 8"
[[ "$ZACAS_RUN" == "1" ]] && VERS="$VERS 9 10"
for v in $VERS; do
    if [[ $v == 3 ]]; then
        for w in $WINDOWS; do CFGS+=("3:$w:0"); done
    elif [[ $v == 2 || $v == 4 || $v == 9 || $v == 10 ]]; then
        for f in $FIRSTLR; do CFGS+=("$v:0:$f"); done
    else
        CFGS+=("$v:0:0")
    fi
done

# --- comprobacion previa: cada configuracion debe ejecutarse con exito -----------------
ERRF=$(mktemp); trap 'rm -f "$ERRF"' EXIT
for cfg in "${CFGS[@]}"; do
    IFS=: read -r v w f <<< "$cfg"
    WFLAG=""; [[ $v == 3 ]] && WFLAG="-w $w"
    LFLAG=""; [[ $f == 1 ]] && LFLAG="-l"
    # shellcheck disable=SC2086
    if ! "$BIN" -t 1 -v "$v" -n 1000 -b "$BINS" -p "$PIN" $RFLAG $WFLAG $LFLAG >/dev/null 2>"$ERRF"; then
        echo "ERROR: la configuracion version=$v ventana=$w firstlr=$f pin='$PIN' no se ejecuta:" >&2
        sed 's/^/    /' "$ERRF" >&2
        exit 1
    fi
done

echo ">> hilos=[${THREADS[*]}]"
echo ">> pin=$PIN  count=$COUNT  windows(v3)=[$WINDOWS]  firstlr(CAS)=[$FIRSTLR]  reps=$REPS  outliers=$OUTLIERS"

echo "version,version_name,window,pin,threads,rep,ops_per_thread,bins,roi_s,retries,ok" > "$CSV"

total=$(( ${#THREADS[@]} * ${#CFGS[@]} * REPS ))
n=0
nfail=0
for t in "${THREADS[@]}"; do
    for cfg in "${CFGS[@]}"; do
        IFS=: read -r v w f <<< "$cfg"
        WFLAG=""; [[ $v == 3 ]] && WFLAG="-w $w"
        LFLAG=""; [[ $f == 1 ]] && LFLAG="-l"
        for r in $(seq 1 "$REPS"); do
            n=$((n + 1))
            printf '\r>> Ejecutando %d/%d (hilos=%d, version=%d, ventana=%d, firstlr=%d, rep=%d)   ' \
                   "$n" "$total" "$t" "$v" "$w" "$f" "$r"
            # shellcheck disable=SC2086
            line=$("$BIN" -t "$t" -v "$v" -n "$OPS" -b "$BINS" -p "$PIN" $RFLAG $WFLAG $LFLAG 2>"$ERRF" \
                   | grep '^CSV,' || true)
            if [[ -z "$line" ]]; then
                nfail=$((nfail + 1))
                if (( nfail <= 5 )); then
                    echo "version=$v ventana=$w firstlr=$f hilos=$t rep=$r: fallo de ejecucion: $(head -1 "$ERRF")" >&2
                fi
                continue
            fi
            # CSV,version,nombre,hilos,ops,bins,ventana,pin,roi,retries,ok
            IFS=',' read -r _ ver name thr ops bins win pin roi retries ok <<< "$line"
            echo "$ver,$name,$win,$pin,$thr,$r,$ops,$bins,$roi,$retries,$ok" >> "$CSV"
        done
    done
done
echo

# ------------------------------------------------- resumen + tablas (awk)
# Columnas del CSV: 1=version 2=name 3=window 4=pin 5=threads 6=rep 7=ops 8=bins
#                   9=roi_s 10=retries 11=ok
awk -F',' -v mode="$OUTLIERS" -v K="$IQR_K" -v mindev="$MIN_DEV" -v reps="$REPS" \
    -v ops="$OPS" -v nbins="$BINS" -v pin="$PIN" -v count="$COUNT" -v tlist="${THREADS[*]}" \
    -v sumcsv="$SUMMARY_CSV" -v widecsv="$WIDE_CSV" \
    -v rwide="$RETRIES_WIDE_CSV" -v rpwide="$RETRIES_OP_WIDE_CSV" '
function sort_arr(a, n,    i, j, x) {          # insercion; sin depender de gawk
    for (i = 2; i <= n; i++) {
        x = a[i]
        for (j = i - 1; j >= 1 && a[j] > x; j--) a[j + 1] = a[j]
        a[j + 1] = x
    }
}
function quantile(a, n, q,    pos, lo, hi) {   # a ordenado, interpolacion lineal
    pos = (n - 1) * q + 1
    lo = int(pos); hi = (lo < n) ? lo + 1 : lo
    return a[lo] + (pos - lo) * (a[hi] - a[lo])
}
function median(a, n) {                        # a ordenado
    return (n % 2) ? a[(n + 1) / 2] : (a[n / 2] + a[n / 2 + 1]) / 2
}
NR == 1 { next }
{
    name = $2
    if (!(name in seen)) {                     # orden de aparicion = orden de columnas
        seen[name] = 1; ncfg++; order[ncfg] = name
        cver[name] = $1; cwin[name] = $3
    }
    k = $5 SUBSEP name
    c = ++cnt[k]
    val[k, c] = $9 * 1000                      # ms
    if ($10 != "NA" && $10 != "") { rc = ++rcnt[k]; rval[k, rc] = $10 + 0 }
    if ($11 != 1) bad[k] = 1
}
END {
    print "threads,version,version_name,window,n,kept,mean_ms,median_ms,std_ms,min_ms,max_ms,retries_median,retries_per_op,ok" > sumcsv

    for (c = 1; c <= ncfg; c++) {
        nm = order[c]
        label[c] = "V" cver[nm] " " nm
    }
    printf "cores" > widecsv
    for (c = 1; c <= ncfg; c++) printf ",%s", label[c] > widecsv
    printf "\n" > widecsv
    if (count == 1) {
        printf "cores" > rwide; printf "cores" > rpwide
        for (c = 1; c <= ncfg; c++) { printf ",%s", label[c] > rwide; printf ",%s", label[c] > rpwide }
        printf "\n" > rwide; printf "\n" > rpwide
    }

    anyret = 0
    nt = split(tlist, T, " ")                  # hilos probados, en orden
    for (ti = 1; ti <= nt; ti++) {
        t = T[ti]
        printf "%d", t > widecsv
        if (count == 1) { printf "%d", t > rwide; printf "%d", t > rpwide }
        for (c = 1; c <= ncfg; c++) {
            nm = order[c]; k = t SUBSEP nm
            n = cnt[k]
            if (n == 0) {
                printf "," > widecsv
                if (count == 1) { printf "," > rwide; printf "," > rpwide }
                continue
            }
            for (i = 1; i <= n; i++) s[i] = val[k, i]
            sort_arr(s, n)
            med = median(s, n)
            lo = s[1]; hi = s[n]                # sin filtro: todo entra
            if (mode == "iqr" && n >= 4) {
                q1 = quantile(s, n, 0.25); q3 = quantile(s, n, 0.75)
                lo = q1 - K * (q3 - q1); hi = q3 + K * (q3 - q1)
                if (lo > med * (1 - mindev)) lo = med * (1 - mindev)   # suelo de tolerancia
                if (hi < med * (1 + mindev)) hi = med * (1 + mindev)
            }
            sum = 0; kept = 0; mn = ""; mx = ""
            for (i = 1; i <= n; i++) {
                x = s[i]
                if (x < lo || x > hi) continue
                sum += x; kept++
                if (mn == "" || x < mn) mn = x
                if (mx == "" || x > mx) mx = x
            }
            mean = sum / kept
            ss = 0
            for (i = 1; i <= n; i++) { x = s[i]; if (x >= lo && x <= hi) ss += (x - mean) ^ 2 }
            sd = (kept > 1) ? sqrt(ss / (kept - 1)) : 0

            rmed = ""
            if (rcnt[k] > 0) {
                for (i = 1; i <= rcnt[k]; i++) r2[i] = rval[k, i]
                sort_arr(r2, rcnt[k]); rmed = median(r2, rcnt[k]); anyret = 1
            }

            rpo = (rmed == "") ? "" : sprintf("%.4f", rmed / (t * ops))
            mean_[k] = mean; kept_[k] = kept; n_[k] = n; rmed_[k] = rmed
            printf "%d,%d,%s,%d,%d,%d,%.6f,%.6f,%.6f,%.6f,%.6f,%s,%s,%d\n",
                   t, cver[nm], nm, cwin[nm], n, kept, mean, med, sd, mn, mx,
                   (rmed == "" ? "" : sprintf("%.0f", rmed)), rpo, (bad[k] ? 0 : 1) > sumcsv
            printf ",%.6f", mean > widecsv
            if (count == 1) {
                printf ",%s", (rmed == "" ? "" : sprintf("%.0f", rmed)) > rwide
                printf ",%s", rpo > rpwide
            }
        }
        printf "\n" > widecsv
        if (count == 1) { printf "\n" > rwide; printf "\n" > rpwide }
    }

    # ---- tabla de tiempos
    printf "\nROI medio (ms) - %d reps, %d ops/hilo, %d bin(es), pin=%s, outliers=%s",
           reps, ops, nbins, pin, mode
    if (mode == "iqr") printf " (K=%s, min=%s%%)", K, mindev * 100
    printf "\n[(-N) = N repeticiones descartadas como outlier; * = resultado incorrecto]\n"
    print_table(0)

    # ---- tabla de reintentos (solo con COUNT=1)
    if (count == 1 && anyret) {
        printf "\nReintentos (mediana de las repeticiones; sc.w o CAS fallidos, suma de todos los hilos)\n"
        print_table(1)
    }
}
function print_table(retmode,    ti, t, c, k, cell, line) {
    printf "%-6s", "Hilos"
    for (c = 1; c <= ncfg; c++) printf " | %-24s", substr(label[c], 1, 24)
    printf "\n"
    line = "------"
    for (c = 1; c <= ncfg; c++) line = line "-+-------------------------"
    print line
    for (ti = 1; ti <= nt; ti++) {
        t = T[ti]
        printf "%-6d", t
        for (c = 1; c <= ncfg; c++) {
            k = t SUBSEP order[c]
            if (n_[k] == 0) { printf " | %-24s", "-"; continue }
            if (retmode) {
                cell = (rmed_[k] == "") ? "-" : sprintf("%.0f", rmed_[k])
            } else {
                cell = sprintf("%.3f", mean_[k])
                if (n_[k] > kept_[k]) cell = cell sprintf(" (-%d)", n_[k] - kept_[k])
                if (bad[k]) cell = cell "*"
            }
            printf " | %-24s", cell
        }
        printf "\n"
    }
}' "$CSV"

echo
echo ">> Datos crudos : $CSV"
echo ">> Resumen      : $SUMMARY_CSV"
echo ">> Formato ancho: $WIDE_CSV   (para el grafico de lineas)"
if [[ "$COUNT" == "1" ]]; then
    echo ">> Reintentos   : $RETRIES_WIDE_CSV  (mediana, totales)"
    echo ">> Reint./op    : $RETRIES_OP_WIDE_CSV  (reintentos por operacion)"
fi

run_section >> "$BENCH_TMP/runs"

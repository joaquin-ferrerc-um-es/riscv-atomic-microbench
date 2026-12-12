#!/usr/bin/env bash
# Compila histogram_atomic.c en la placa RISC-V y ejecuta todas las combinaciones
# hilos (1..MAXT) x configuraciones (versiones 1..8; la v3 admite varias ventanas).
# Imprime tablas y genera tres CSV:
#   - $CSV          : una fila por ejecucion (datos crudos, con todos los outliers)
#   - $SUMMARY_CSV  : una fila por (hilos, configuracion) con media filtrada, mediana...
#   - $WIDE_CSV     : mean_ms en formato ancho (cores x configuraciones), listo para graficar
#   Con COUNT=1 ademas:
#   - $RETRIES_WIDE_CSV    : mediana de reintentos totales, formato ancho
#   - $RETRIES_OP_WIDE_CSV : reintentos por operacion (reintentos / (hilos*OPS)), formato ancho
#
# Variables de entorno opcionales:
#   COMPILERS   compiladores a probar      (defecto: "gcc clang")
#                 el barrido completo se hace con CADA compilador (los que no esten
#                 instalados se saltan con un aviso). Cada uno genera sus CSV con el
#                 sufijo _<compilador> (results_gcc.csv, summary_clang.csv...) y al final
#                 se genera compare_<cc2>_vs_<cc1>.csv con el cociente de tiempos.
#   COMPILER_GEN 1 = incluir las versiones 6-8 (defecto: 1), escritas en C con builtins
#                 (__atomic_*) para que el compilador genere el atomico: 6 fetch_add,
#                 7 CAS entero, 8 CAS float. Las versiones 1-5 usan asm inline, asi que
#                 el compilador solo afecta al codigo que las rodea; las 6-8 son las que
#                 realmente muestran diferencias de generacion de codigo. 0 = solo 1-5.
#   CFLAGS      flags de compilacion       (defecto: -O2 -pthread)   [hace falta -O2]
#   MAXT        maximo de hilos            (defecto: 8)
#   REPS        repeticiones               (defecto: 5)
#   OPS         operaciones por hilo       (defecto: 32768)
#   BINS        bins del histograma        (defecto: 1)
#   COUNT       1 = contar reintentos (-r) (defecto: 0)
#   PIN         pinning: seq | alt | lista (defecto: seq)   ej. PIN=0:4:1:5:2:6:3:7
#                 se pueden dar VARIOS separados por espacios: PIN="seq alt". Se ejecuta
#                 el barrido completo para cada uno y cada pinning genera sus propios CSV
#                 con el sufijo _<pin> (los ':' pasan a '-'), p.ej. results_alt.csv
#   WINDOWS     ventanas para la v3        (defecto: "0")   ej. WINDOWS="0 8 32"
#                 cada valor N>0 mete N instrucciones enteras entre lr y sc y
#                 aparece como una columna extra "int_add_in_lrsc+wN"
#   FIRSTLR     para las versiones CAS (2 y 4)       (defecto: "0")   ej. FIRSTLR="0 1"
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
#
# Tambien se guarda el ensamblador generado: histogram_atomic_<cc>.s
#
# Nota: con COUNT=1 el programa ejecuta la variante con conteo; para medir tiempos
# "limpios" usa COUNT=0.

set -uo pipefail
cd "$(dirname "$0")"

COMPILERS=${COMPILERS:-"gcc clang"}
COMPILER_GEN=${COMPILER_GEN:-1}
CFLAGS=${CFLAGS:-"-O2 -pthread"}
MAXT=${MAXT:-8}
REPS=${REPS:-5}
OPS=${OPS:-32768}
BINS=${BINS:-1}
COUNT=${COUNT:-0}
PIN=${PIN:-seq}
WINDOWS=${WINDOWS:-0}
FIRSTLR=${FIRSTLR:-0}
OUTLIERS=${OUTLIERS:-iqr}
IQR_K=${IQR_K:-1.5}
MIN_DEV=${MIN_DEV:-0.02}
CSV=${CSV:-results.csv}
SUMMARY_CSV=${SUMMARY_CSV:-summary.csv}
WIDE_CSV=${WIDE_CSV:-summary_wide.csv}
RETRIES_WIDE_CSV=${RETRIES_WIDE_CSV:-summary_retries_wide.csv}
RETRIES_OP_WIDE_CSV=${RETRIES_OP_WIDE_CSV:-summary_retries_op_wide.csv}

# --- varios compiladores: una ejecucion completa por cada uno ------------------------
if [[ -z "${_BENCH_CHILD:-}" ]]; then
    AVAIL=()
    for c in $COMPILERS; do
        if command -v "$c" >/dev/null 2>&1; then AVAIL+=("$c")
        else echo "Aviso: compilador '$c' no encontrado, se omite" >&2; fi
    done
    (( ${#AVAIL[@]} )) || { echo "Error: no hay ningun compilador disponible ($COMPILERS)" >&2; exit 1; }
    for c in "${AVAIL[@]}"; do
        cn=${c##*/}
        echo
        echo "################ COMPILADOR: $c ($($c --version 2>&1 | head -1)) ################"
        _BENCH_CHILD=1 CC="$c" CCNAME="$cn" \
        CSV="${CSV%.csv}_$cn.csv" \
        SUMMARY_CSV="${SUMMARY_CSV%.csv}_$cn.csv" \
        WIDE_CSV="${WIDE_CSV%.csv}_$cn.csv" \
        RETRIES_WIDE_CSV="${RETRIES_WIDE_CSV%.csv}_$cn.csv" \
        RETRIES_OP_WIDE_CSV="${RETRIES_OP_WIDE_CSV%.csv}_$cn.csv" \
        "$0" || exit 1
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
                out="compare_${cn}_vs_${base}$tag.csv"
                [[ -s "$f1" && -s "$f2" ]] || continue
                awk -F',' -v a="$base" -v b="$cn" -v out="$out" -v pin="$P" '
                FNR == 1 { next }
                FILENAME == ARGV[1] { m1[$1 SUBSEP $3] = $7; ver[$3] = $2; if (!($3 in seen)) { seen[$3] = 1; order[++nc] = $3 }
                                      if ($1 > maxt) maxt = $1; next }
                { m2[$1 SUBSEP $3] = $7 }
                END {
                    print "threads,version,version_name,mean_ms_" a ",mean_ms_" b ",ratio_" b "_over_" a > out
                    for (t = 1; t <= maxt; t++)
                        for (c = 1; c <= nc; c++) {
                            k = t SUBSEP order[c]
                            if ((k in m1) && (k in m2) && m1[k] > 0)
                                printf "%d,%d,%s,%.6f,%.6f,%.4f\n", t, ver[order[c]], order[c], m1[k], m2[k], m2[k] / m1[k] > out
                        }
                    printf "\nCociente de tiempo medio %s / %s  (pin=%s; <1 = %s mas rapido, >1 = mas lento)\n", b, a, pin, b
                    printf "%-6s", "Hilos"
                    for (c = 1; c <= nc; c++) printf " | %-24s", substr("V" ver[order[c]] " " order[c], 1, 24)
                    printf "\n"
                    for (t = 1; t <= maxt; t++) {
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
    exit 0
fi
BIN=./histogram_atomic_${CCNAME:-$(basename "$CC")}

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
        "$0" || exit 1
    done
    exit 0
fi

SRC=histogram_atomic.c

RFLAG=""; [[ "$COUNT" == "1" ]] && RFLAG="-r"

echo ">> Compilando: $CC $CFLAGS -o $BIN $SRC -lm"
# shellcheck disable=SC2086
$CC $CFLAGS -o "$BIN" "$SRC" -lm || { echo "Error de compilacion"; exit 1; }
# shellcheck disable=SC2086
$CC $CFLAGS -S -o "${BIN}.s" "$SRC" 2>/dev/null || true

NCPU=$(nproc)
if (( MAXT > NCPU )); then
    echo "Aviso: MAXT=$MAXT > $NCPU cores online, se limita a $NCPU"
    MAXT=$NCPU
fi

# Configuraciones "version:ventana:firstlr". Solo la v3 recorre WINDOWS y solo las
# CAS (v2 y v4) recorren FIRSTLR.
CFGS=()
VERS="1 2 3 4 5"; [[ "$COMPILER_GEN" == "1" ]] && VERS="$VERS 6 7 8"
for v in $VERS; do
    if [[ $v == 3 ]]; then
        for w in $WINDOWS; do CFGS+=("3:$w:0"); done
    elif [[ $v == 2 || $v == 4 ]]; then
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

echo ">> pin=$PIN  count=$COUNT  windows(v3)=[$WINDOWS]  firstlr(v2,v4)=[$FIRSTLR]  reps=$REPS  outliers=$OUTLIERS"

echo "version,version_name,window,pin,threads,rep,ops_per_thread,bins,roi_s,retries,ok" > "$CSV"

total=$(( MAXT * ${#CFGS[@]} * REPS ))
n=0
nfail=0
for t in $(seq 1 "$MAXT"); do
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
    -v ops="$OPS" -v nbins="$BINS" -v pin="$PIN" -v count="$COUNT" \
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
    if ($5 > maxt) maxt = $5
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
    for (t = 1; t <= maxt; t++) {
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
function print_table(retmode,    t, c, k, cell, line) {
    printf "%-6s", "Hilos"
    for (c = 1; c <= ncfg; c++) printf " | %-24s", substr(label[c], 1, 24)
    printf "\n"
    line = "------"
    for (c = 1; c <= ncfg; c++) line = line "-+-------------------------"
    print line
    for (t = 1; t <= maxt; t++) {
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

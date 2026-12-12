#define _GNU_SOURCE

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <time.h>
#include <pthread.h>
#include <sched.h>
#include <unistd.h>
#include <stdint.h>
#include <getopt.h>
#include <setjmp.h>
#include <signal.h>

/*
 * Histograma atomico para RISC-V con 10 variantes de suma:
 *   1: entera,         amoadd.w
 *   2: entera,         CAS implementado con lr/sc (el add queda FUERA del bucle lr/sc)
 *   3: entera,         add DENTRO del bucle lr/sc
 *   4: punto flotante, CAS implementado con lr/sc (el fadd queda FUERA del bucle lr/sc)
 *   5: punto flotante, fadd DENTRO del bucle lr/sc
 *   6: entera,         __atomic_fetch_add       (codigo generado por el compilador)
 *   7: entera,         __atomic_compare_exchange (idem)
 *   8: punto flotante, __atomic_compare_exchange (idem)
 *   9: entera,         como la 2 pero con amocas.w en lugar de lr/sc
 *  10: punto flotante, como la 4 pero con amocas.w en lugar de lr/sc
 *
 * Las versiones 9 y 10 necesitan una CPU con la extension Zacas. Si no la tiene, el
 * programa lo detecta y termina con un error (codigo 3) sin medir nada.
 * Ojo: si se compila con Zacas en -march, los CAS de las versiones 7 y 8 tambien pasan a
 * ser amocas (lo decide el compilador). Las versiones 1-5 no cambian.
 *
 * Uso: ./histogram_atomic -t <hilos> -v <version 1..10> [-n ops] [-b bins]
 *                         [-r] [-p <pinning>] [-w <ventana>] [-l]
 *      ./histogram_atomic -z
 *
 *   -r  Cuenta reintentos (sc.w fallidos / CAS fallidos). Sin -r se ejecutan bucles
 *       distintos que NO contienen ninguna instruccion de conteo. La eleccion se hace
 *       una sola vez antes del ROI y 'CNT' es constante en cada copia del bucle, asi
 *       que el compilador elimina el conteo (hay que compilar con -O2).
 *
 *   -p  Pinning de los hilos (el hilo i va a pin[i % npin]):
 *         seq          0,1,2,...,N-1                     (defecto)
 *         alt          alterna las dos mitades de cores: 0,N/2,1,N/2+1,...
 *                      (con 8 cores: 0,4,1,5,2,6,3,7)
 *         c0:c1:c2...  lista explicita de CPUs separada por ':' (ej. 0:4:1:5)
 *
 *   -w  Solo version 3. Mete N instrucciones enteras DEPENDIENTES entre el lr y el sc
 *       para alargar la ventana de la reserva sin usar punto flotante.
 *       N en {0,1,2,4,8,16,32,64}. Son N-1 'addi nw,nw,1' y un 'addi nw,nw,-(N-1)',
 *       de modo que el valor final no cambia y el sc depende de toda la cadena.
 *
 *   -l  Solo versiones CAS (2, 4, 9 y 10). El primer load de cada intento (el que lee el valor
 *       antiguo antes de calcular el nuevo) se hace con lr.w en lugar de un load normal:
 *         normal:  load -> (f)add -> lr -> bne -> sc
 *         -l:      lr   -> (f)add -> lr -> bne -> sc
 *       El primer lr no tiene sc asociado; su reserva se descarta al ejecutar el segundo
 *       lr. Sirve para estudiar en que estado de coherencia (compartido o exclusivo)
 *       trae la linea el lr, comparando tiempos y reintentos con y sin -l.
 *       En las versiones 9 y 10 la secuencia es  lr -> (f)add -> amocas.
 *
 *   -z  Solo comprueba si la CPU ejecuta amocas.w y termina: codigo 0 = si, 3 = no.
 */

#define MAX_THREADS     256
#define CACHELINE       64
#define DEFAULT_OPS     (32 * 1024)
#define DEFAULT_BINS    1
#define NUM_VERSIONS    10

static const char *version_names[NUM_VERSIONS + 1] = {
    "",
    "int_amoadd",
    "int_cas_lrsc",
    "int_add_in_lrsc",
    "float_cas_lrsc",
    "float_fadd_in_lrsc",
    /* 6-8: codigo generado por el COMPILADOR (builtins, sin asm inline) */
    "cc_int_fetch_add",
    "cc_int_cas",
    "cc_float_cas",
    /* 9-10: CAS con amocas.w (extension Zacas) */
    "int_cas_amocas",
    "float_cas_amocas",
};

static const int allowed_win[] = {0, 1, 2, 4, 8, 16, 32, 64};

typedef struct __attribute__((aligned(CACHELINE))) {
    int      id;
    uint64_t t0;       // ns, justo despues de la barrera
    uint64_t t1;       // ns, al terminar el bucle
    uint64_t retries;  // reintentos (solo con -r)
} thread_data_t;

static thread_data_t tdata[MAX_THREADS];
static pthread_barrier_t barrier;

static uint32_t *bins;      // los "bins" del histograma (32 bits cada uno)
static int version = 1;
static long ops_per_thread = DEFAULT_OPS;
static int num_bins = DEFAULT_BINS;
static int count_retries = 0;           // -r
static int win = 0;                     // -w
static int win_given = 0;
static int first_lr = 0;                // -l
static const char *pin_spec = "seq";    // -p
static int pin_cpu[MAX_THREADS];
static int npin = 0;

#if defined(__riscv_xlen) && __riscv_xlen == 64
#define SEXT_ASM(r) "sext.w " r ", " r "\n\t"
#else
#define SEXT_ASM(r) ""
#endif

static inline uint64_t get_nanos(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + ts.tv_nsec;
}

/* ---------------------------------------------------------------- */
/* Primitivas                                                       */
/* ---------------------------------------------------------------- */

/* V1: amoadd.w */
static inline void amo_add_w(uint32_t *addr, int32_t inc) {
    asm volatile("amoadd.w.aqrl zero, %[inc], (%[addr])"
                 :
                 : [addr] "r"(addr), [inc] "r"(inc)
                 : "memory");
}

/* CAS de 32 bits con lr/sc. Devuelve el valor observado en memoria;
 * hay exito si devuelve 'expected'. Solo se reintenta internamente si
 * falla el sc.w (como hace el compilador con compare_exchange_strong). */
static inline uint32_t cas_w(uint32_t *addr, uint32_t expected, uint32_t desired) {
    uint64_t old;
    uint64_t status;
    uint64_t exp = expected;
    asm volatile(
        SEXT_ASM("%[exp]")
        "1:                                  \n\t"
        "lr.w.aq   %[old], (%[addr])         \n\t"
        "bne       %[old], %[exp], 2f        \n\t"
        "sc.w.rl   %[status], %[des], (%[addr]) \n\t"
        "bnez      %[status], 1b             \n\t"
        "2:                                  \n\t"
        : [old] "=&r"(old), [status] "=&r"(status), [exp] "+&r"(exp)
        : [addr] "r"(addr), [des] "r"(desired)
        : "memory");
    return (uint32_t)old;
}

/* CAS de 32 bits con amocas.w (Zacas). Misma interfaz que cas_w. amocas compara los 32
 * bits bajos de rd con la memoria, escribe 'desired' si coinciden y deja en rd el valor
 * observado; no puede fallar de forma espuria, asi que no lleva bucle interno.
 * Si el compilador no conoce Zacas se emite la misma instruccion codificada a mano:
 * opcode AMO, funct3=010 (.w), funct5=00101 con aq=rl=1 -> funct7=0x17. */
#if defined(__riscv_zacas)
#define AMOCAS_W_ASM "amocas.w.aqrl %[old], %[des], (%[addr]) \n\t"
#else
#define AMOCAS_W_ASM ".insn r 0x2f, 0x2, 0x17, %[old], %[addr], %[des] \n\t"
#endif
static inline uint32_t cas_w_amocas(uint32_t *addr, uint32_t expected, uint32_t desired) {
    uint64_t old = expected;
    asm volatile(AMOCAS_W_ASM
                 : [old] "+r"(old)
                 : [addr] "r"(addr), [des] "r"(desired)
                 : "memory");
    return (uint32_t)old;
}

/* Comprueba si la CPU ejecuta amocas.w: la prueba (un CAS con exito y otro fallido) y
 * captura SIGILL. No depende de que el kernel anuncie la extension. */
static sigjmp_buf zacas_jmp;
static void on_sigill(int sig) { (void)sig; siglongjmp(zacas_jmp, 1); }

static int cpu_has_zacas(void) {
    struct sigaction sa, prev;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_sigill;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGILL, &sa, &prev);
    volatile int ok = 0;
    if (sigsetjmp(zacas_jmp, 1) == 0) {
        static uint32_t x = 5;
        x = 5;
        int hit  = cas_w_amocas(&x, 5, 7) == 5 && x == 7;
        int miss = cas_w_amocas(&x, 5, 9) == 7 && x == 7;
        ok = hit && miss;
    }
    sigaction(SIGILL, &prev, NULL);
    return ok;
}

/* Primer load como LR (opcion -l): lr.w sin sc asociado. Devuelve el valor leido.
 * Se usa lr.w simple (sin .aq) para parecerse lo maximo posible al load relajado. */
static inline uint32_t lr_w(uint32_t *addr) {
    uint64_t v;
    asm volatile("lr.w %[v], (%[addr])"
                 : [v] "=r"(v)
                 : [addr] "r"(addr)
                 : "memory");
    return (uint32_t)v;
}

/* V3: suma entera dentro del bucle lr/sc, sin conteo (ventana 0). */
static inline void lrsc_add_int(uint32_t *addr, int32_t inc) {
    uint64_t old, nw, status;
    asm volatile(
        "1:                                  \n\t"
        "lr.w.aq   %[old], (%[addr])         \n\t"
        "add       %[nw], %[old], %[inc]     \n\t"
        "sc.w.rl   %[status], %[nw], (%[addr]) \n\t"
        "bnez      %[status], 1b             \n\t"
        : [old] "=&r"(old), [nw] "=&r"(nw), [status] "=&r"(status)
        : [addr] "r"(addr), [inc] "r"(inc)
        : "memory");
}

/* V3 con conteo (ventana 0): devuelve el numero de sc.w fallidos. */
static inline uint64_t lrsc_add_int_cnt(uint32_t *addr, int32_t inc) {
    uint64_t retries = 0;
    uint64_t old, nw, status;
    asm volatile(
        "1:                                  \n\t"
        "lr.w.aq   %[old], (%[addr])         \n\t"
        "add       %[nw], %[old], %[inc]     \n\t"
        "sc.w.rl   %[status], %[nw], (%[addr]) \n\t"
        "beqz      %[status], 2f             \n\t"
        "addi      %[retries], %[retries], 1 \n\t"
        "j         1b                        \n\t"
        "2:                                  \n\t"
        : [old] "=&r"(old), [nw] "=&r"(nw), [status] "=&r"(status),
          [retries] "+r"(retries)
        : [addr] "r"(addr), [inc] "r"(inc)
        : "memory");
    return retries;
}

/* V3 con ventana alargada: N instrucciones enteras dependientes entre lr y sc.
 * N = M + 1: M veces 'addi nw,nw,1' y un 'addi nw,nw,-M'. Genera la version sin
 * conteo (lrsc_add_int_w<N>) y con conteo (lrsc_add_int_wc<N>). */
#define DEF_V3W(N, M)                                                          \
static inline void lrsc_add_int_w##N(uint32_t *addr, int32_t inc) {            \
    uint64_t old, nw, status;                                                  \
    asm volatile(                                                              \
        "1:                                  \n\t"                             \
        "lr.w.aq   %[old], (%[addr])         \n\t"                             \
        "add       %[nw], %[old], %[inc]     \n\t"                             \
        ".rept " #M "                        \n\t"                             \
        "addi      %[nw], %[nw], 1           \n\t"                             \
        ".endr                               \n\t"                             \
        "addi      %[nw], %[nw], -" #M "     \n\t"                             \
        "sc.w.rl   %[status], %[nw], (%[addr]) \n\t"                           \
        "bnez      %[status], 1b             \n\t"                             \
        : [old] "=&r"(old), [nw] "=&r"(nw), [status] "=&r"(status)             \
        : [addr] "r"(addr), [inc] "r"(inc)                                     \
        : "memory");                                                           \
}                                                                              \
static inline uint64_t lrsc_add_int_wc##N(uint32_t *addr, int32_t inc) {       \
    uint64_t retries = 0;                                                      \
    uint64_t old, nw, status;                                                  \
    asm volatile(                                                              \
        "1:                                  \n\t"                             \
        "lr.w.aq   %[old], (%[addr])         \n\t"                             \
        "add       %[nw], %[old], %[inc]     \n\t"                             \
        ".rept " #M "                        \n\t"                             \
        "addi      %[nw], %[nw], 1           \n\t"                             \
        ".endr                               \n\t"                             \
        "addi      %[nw], %[nw], -" #M "     \n\t"                             \
        "sc.w.rl   %[status], %[nw], (%[addr]) \n\t"                           \
        "beqz      %[status], 2f             \n\t"                             \
        "addi      %[retries], %[retries], 1 \n\t"                             \
        "j         1b                        \n\t"                             \
        "2:                                  \n\t"                             \
        : [old] "=&r"(old), [nw] "=&r"(nw), [status] "=&r"(status),            \
          [retries] "+r"(retries)                                              \
        : [addr] "r"(addr), [inc] "r"(inc)                                     \
        : "memory");                                                           \
    return retries;                                                            \
}

DEF_V3W(1, 0)
DEF_V3W(2, 1)
DEF_V3W(4, 3)
DEF_V3W(8, 7)
DEF_V3W(16, 15)
DEF_V3W(32, 31)
DEF_V3W(64, 63)

/* V5: fadd.s dentro del bucle lr/sc, sin conteo. */
static inline void lrsc_add_float(uint32_t *addr, float inc) {
    uint64_t old, nw, status;
    asm volatile(
        "1:                                  \n\t"
        "lr.w.aq   %[old], (%[addr])         \n\t"
        "fmv.w.x   ft0, %[old]               \n\t"
        "fadd.s    ft0, ft0, %[inc]          \n\t"
        "fmv.x.w   %[nw], ft0                \n\t"
        "sc.w.rl   %[status], %[nw], (%[addr]) \n\t"
        "bnez      %[status], 1b             \n\t"
        : [old] "=&r"(old), [nw] "=&r"(nw), [status] "=&r"(status)
        : [addr] "r"(addr), [inc] "f"(inc)
        : "memory", "ft0");
}

/* V5 con conteo: devuelve el numero de sc.w fallidos. */
static inline uint64_t lrsc_add_float_cnt(uint32_t *addr, float inc) {
    uint64_t retries = 0;
    uint64_t old, nw, status;
    asm volatile(
        "1:                                  \n\t"
        "lr.w.aq   %[old], (%[addr])         \n\t"
        "fmv.w.x   ft0, %[old]               \n\t"
        "fadd.s    ft0, ft0, %[inc]          \n\t"
        "fmv.x.w   %[nw], ft0                \n\t"
        "sc.w.rl   %[status], %[nw], (%[addr]) \n\t"
        "beqz      %[status], 2f             \n\t"
        "addi      %[retries], %[retries], 1 \n\t"
        "j         1b                        \n\t"
        "2:                                  \n\t"
        : [old] "=&r"(old), [nw] "=&r"(nw), [status] "=&r"(status),
          [retries] "+r"(retries)
        : [addr] "r"(addr), [inc] "f"(inc)
        : "memory", "ft0");
    return retries;
}

/* ---------------------------------------------------------------- */
/* Hilo                                                             */
/* ---------------------------------------------------------------- */

/* Bucles de V3 y seleccion de ventana. Todo se decide ANTES de entrar en el bucle. */
#define V3_LOOP(FN)                                                            \
    for (long i = 0; i < n; ++i)                                               \
        for (int j = 0; j < nb; ++j)                                           \
            FN(&bins[j], 1)

#define V3_LOOP_C(FN)                                                          \
    for (long i = 0; i < n; ++i)                                               \
        for (int j = 0; j < nb; ++j)                                           \
            retries += FN(&bins[j], 1)

#define V3_SWITCH(L, F0, F1, F2, F4, F8, F16, F32, F64)                        \
    switch (win) {                                                             \
    case 0:  L(F0);  break;                                                    \
    case 1:  L(F1);  break;                                                    \
    case 2:  L(F2);  break;                                                    \
    case 4:  L(F4);  break;                                                    \
    case 8:  L(F8);  break;                                                    \
    case 16: L(F16); break;                                                    \
    case 32: L(F32); break;                                                    \
    default: L(F64); break;                                                    \
    }

/* Bucles CAS, compartidos por lr/sc (v2, v4) y amocas (v9, v10): CAS es la primitiva. */
#define INT_CAS_LOOP(CNT, FLR, CAS)                                            \
    for (long i = 0; i < n; ++i)                                               \
        for (int j = 0; j < nb; ++j) {                                         \
            uint32_t *p = &bins[j];                                            \
            for (;;) {                                                         \
                uint32_t old = (FLR) ? lr_w(p)                                 \
                                     : __atomic_load_n(p, __ATOMIC_RELAXED);   \
                if (CAS(p, old, old + 1) == old) break;                        \
                if (CNT) ++retries;                                            \
            }                                                                  \
        }

#define FLOAT_CAS_LOOP(CNT, FLR, CAS)                                          \
    for (long i = 0; i < n; ++i)                                               \
        for (int j = 0; j < nb; ++j) {                                         \
            uint32_t *p = &bins[j];                                            \
            for (;;) {                                                         \
                uint32_t ob = (FLR) ? lr_w(p)                                  \
                                    : __atomic_load_n(p, __ATOMIC_RELAXED);    \
                float f;                                                       \
                memcpy(&f, &ob, sizeof f);                                     \
                f += 1.0f;                                                     \
                uint32_t nbits;                                                \
                memcpy(&nbits, &f, sizeof nbits);                              \
                if (CAS(p, ob, nbits) == ob) break;                            \
                if (CNT) ++retries;                                            \
            }                                                                  \
        }

/* Cuerpo de cada version. 'CNT' y 'FLR' son constantes (0/1) en cada expansion. */
#define BODY(CNT, FLR)                                                          \
    do {                                                                       \
        switch (version) {                                                     \
        case 1:                                                                \
            for (long i = 0; i < n; ++i)                                       \
                for (int j = 0; j < nb; ++j)                                   \
                    amo_add_w(&bins[j], 1);                                    \
            break;                                                             \
        case 2:                                                                \
            INT_CAS_LOOP(CNT, FLR, cas_w);                                     \
            break;                                                             \
        case 3:                                                                \
            if (CNT) {                                                         \
                V3_SWITCH(V3_LOOP_C, lrsc_add_int_cnt, lrsc_add_int_wc1,       \
                          lrsc_add_int_wc2, lrsc_add_int_wc4,                  \
                          lrsc_add_int_wc8, lrsc_add_int_wc16,                 \
                          lrsc_add_int_wc32, lrsc_add_int_wc64)                \
            } else {                                                           \
                V3_SWITCH(V3_LOOP, lrsc_add_int, lrsc_add_int_w1,              \
                          lrsc_add_int_w2, lrsc_add_int_w4,                    \
                          lrsc_add_int_w8, lrsc_add_int_w16,                   \
                          lrsc_add_int_w32, lrsc_add_int_w64)                  \
            }                                                                  \
            break;                                                             \
        case 4:                                                                \
            FLOAT_CAS_LOOP(CNT, FLR, cas_w);                                   \
            break;                                                             \
        case 5:                                                                \
            for (long i = 0; i < n; ++i)                                       \
                for (int j = 0; j < nb; ++j) {                                 \
                    if (CNT) retries += lrsc_add_float_cnt(&bins[j], 1.0f);    \
                    else     lrsc_add_float(&bins[j], 1.0f);                   \
                }                                                              \
            break;                                                             \
        case 6:                                                                \
            for (long i = 0; i < n; ++i)                                       \
                for (int j = 0; j < nb; ++j)                                   \
                    __atomic_fetch_add(&bins[j], 1u, __ATOMIC_SEQ_CST);        \
            break;                                                             \
        case 7:                                                                \
            for (long i = 0; i < n; ++i)                                       \
                for (int j = 0; j < nb; ++j) {                                 \
                    uint32_t *p = &bins[j];                                    \
                    uint32_t old = __atomic_load_n(p, __ATOMIC_RELAXED);       \
                    while (!__atomic_compare_exchange_n(p, &old, old + 1, 1,   \
                               __ATOMIC_SEQ_CST, __ATOMIC_RELAXED))            \
                        if (CNT) ++retries;                                    \
                }                                                              \
            break;                                                             \
        case 8:                                                                \
            for (long i = 0; i < n; ++i)                                       \
                for (int j = 0; j < nb; ++j) {                                 \
                    float *fp = (float *)&bins[j];                             \
                    float expd, des;                                           \
                    __atomic_load(fp, &expd, __ATOMIC_RELAXED);                \
                    do {                                                       \
                        des = expd + 1.0f;                                     \
                        if (__atomic_compare_exchange(fp, &expd, &des, 1,      \
                                   __ATOMIC_SEQ_CST, __ATOMIC_RELAXED)) break; \
                        if (CNT) ++retries;                                    \
                    } while (1);                                               \
                }                                                              \
            break;                                                             \
        case 9:                                                                \
            INT_CAS_LOOP(CNT, FLR, cas_w_amocas);                              \
            break;                                                             \
        case 10:                                                               \
            FLOAT_CAS_LOOP(CNT, FLR, cas_w_amocas);                            \
            break;                                                             \
        }                                                                      \
    } while (0)

static void *worker(void *arg) {
    thread_data_t *me = (thread_data_t *)arg;
    uint64_t retries = 0;
    const long n = ops_per_thread;
    const int nb = num_bins;
    const int cnt = count_retries;
    const int flr = first_lr;

    pthread_barrier_wait(&barrier);

    uint64_t t0, t1;
    if (cnt) {
        if (flr) { t0 = get_nanos(); BODY(1, 1); t1 = get_nanos(); }
        else     { t0 = get_nanos(); BODY(1, 0); t1 = get_nanos(); }
    } else {
        if (flr) { t0 = get_nanos(); BODY(0, 1); t1 = get_nanos(); }
        else     { t0 = get_nanos(); BODY(0, 0); t1 = get_nanos(); }
    }

    me->t0 = t0;
    me->t1 = t1;
    me->retries = retries;
    return NULL;
}

/* ---------------------------------------------------------------- */
/* Pinning                                                          */
/* ---------------------------------------------------------------- */

/* Rellena pin_cpu[]/npin segun la especificacion. Devuelve 0 si es valida. */
static int build_pin(const char *spec, long ncpu) {
    if (ncpu > MAX_THREADS) ncpu = MAX_THREADS;

    if (strcmp(spec, "seq") == 0) {
        for (int k = 0; k < ncpu; ++k) pin_cpu[k] = k;
        npin = (int)ncpu;
        return 0;
    }
    if (strcmp(spec, "alt") == 0) {
        int h = (int)(ncpu / 2), a = 0, b = h, k = 0;
        while (k < ncpu) {
            if (a < h)    pin_cpu[k++] = a++;
            if (k < ncpu && b < ncpu) pin_cpu[k++] = b++;
        }
        npin = (int)ncpu;
        return 0;
    }

    char buf[1024];
    if (strlen(spec) >= sizeof buf) return -1;
    strcpy(buf, spec);
    npin = 0;
    char *save = NULL;
    for (char *tok = strtok_r(buf, ":", &save); tok; tok = strtok_r(NULL, ":", &save)) {
        char *end;
        long c = strtol(tok, &end, 10);
        if (*end != '\0' || c < 0 || c >= CPU_SETSIZE || npin >= MAX_THREADS) return -1;
        pin_cpu[npin++] = (int)c;
    }
    return npin > 0 ? 0 : -1;
}

/* ---------------------------------------------------------------- */
/* main                                                             */
/* ---------------------------------------------------------------- */

static void usage(const char *p) {
    fprintf(stderr,
        "Uso: %s -t <hilos> -v <version> [-n ops_por_hilo] [-b bins] [-r] [-p pin] [-w N] [-l]\n"
        "     %s -z\n"
        "  -t  numero de hilos\n"
        "  -v  version de suma:\n"
        "        1 = entera, amoadd\n"
        "        2 = entera, CAS (lr/sc)\n"
        "        3 = entera, add dentro del bucle lr/sc\n"
        "        4 = float,  CAS (lr/sc)\n"
        "        5 = float,  fadd dentro del bucle lr/sc\n"
        "        6 = entera, __atomic_fetch_add (compilador)\n"
        "        7 = entera, CAS __atomic_compare_exchange (compilador)\n"
        "        8 = float,  CAS __atomic_compare_exchange (compilador)\n"
        "        9 = entera, CAS (amocas, requiere Zacas)\n"
        "       10 = float,  CAS (amocas, requiere Zacas)\n"
        "  -n  operaciones por hilo (defecto %d)\n"
        "  -b  numero de bins del histograma (defecto %d)\n"
        "  -r  contar reintentos (por defecto NO se cuentan)\n"
        "  -p  pinning: seq (defecto) | alt | lista de CPUs separada por ':' (ej. 0:4:1:5)\n"
        "  -w  solo v3: N instrucciones enteras entre lr y sc, N en {0,1,2,4,8,16,32,64}\n"
        "  -l  solo v2, v4, v9 y v10 (CAS): el primer load de cada intento se hace con lr.w\n"
        "  -z  comprobar si la CPU ejecuta amocas (Zacas) y salir: codigo 0 = si, 3 = no\n",
        p, p, DEFAULT_OPS, DEFAULT_BINS);
}

int main(int argc, char **argv) {
    int num_threads = 1;
    int opt;

    while ((opt = getopt(argc, argv, "t:v:n:b:rp:w:lzh")) != -1) {
        switch (opt) {
        case 't': num_threads = atoi(optarg); break;
        case 'v': version = atoi(optarg); break;
        case 'n': ops_per_thread = atol(optarg); break;
        case 'b': num_bins = atoi(optarg); break;
        case 'r': count_retries = 1; break;
        case 'p': pin_spec = optarg; break;
        case 'w': win = atoi(optarg); win_given = 1; break;
        case 'l': first_lr = 1; break;
        case 'z': {
            int z = cpu_has_zacas();
            printf("zacas=%d\n", z);
            return z ? 0 : 3;
        }
        default:  usage(argv[0]); return 1;
        }
    }

    if (num_threads < 1 || num_threads > MAX_THREADS ||
        version < 1 || version > NUM_VERSIONS ||
        ops_per_thread < 1 || num_bins < 1) {
        usage(argv[0]);
        return 1;
    }

    int win_ok = 0;
    for (size_t k = 0; k < sizeof allowed_win / sizeof allowed_win[0]; ++k)
        if (win == allowed_win[k]) win_ok = 1;
    if (!win_ok) {
        fprintf(stderr, "Ventana -w %d no valida (permitidas: 0,1,2,4,8,16,32,64)\n", win);
        return 1;
    }
    if (win_given && win != 0 && version != 3) {
        fprintf(stderr, "Aviso: -w solo afecta a la version 3; se ignora\n");
        win = 0;
    }

    if (first_lr && version != 2 && version != 4 && version != 9 && version != 10) {
        fprintf(stderr, "Aviso: -l solo afecta a las versiones 2, 4, 9 y 10; se ignora\n");
        first_lr = 0;
    }
    if (version >= 9 && !cpu_has_zacas()) {
        fprintf(stderr, "La version %d usa amocas y esta CPU no tiene la extension Zacas\n", version);
        return 3;
    }

    long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
    if (ncpu < 1) ncpu = 1;

    if (build_pin(pin_spec, ncpu) != 0) {
        fprintf(stderr, "Pinning '%s' no valido (usa seq, alt o lista tipo 0:4:1:5)\n", pin_spec);
        return 1;
    }
    if (num_threads > npin)
        fprintf(stderr, "Aviso: %d hilos > %d CPUs en el pinning; se reutilizan cores\n",
                num_threads, npin);

    size_t bytes = ((size_t)num_bins * sizeof(uint32_t) + CACHELINE - 1) & ~(size_t)(CACHELINE - 1);
    if (posix_memalign((void **)&bins, CACHELINE, bytes) != 0) {
        fprintf(stderr, "Error reservando memoria\n");
        return 1;
    }
    memset(bins, 0, bytes);   // 0 entero == 0.0f

    pthread_barrier_init(&barrier, NULL, num_threads);

    pthread_t tid[MAX_THREADS];
    for (int i = 0; i < num_threads; ++i) {
        tdata[i].id = i;

        pthread_attr_t attr;
        pthread_attr_init(&attr);
        cpu_set_t cpuset;
        CPU_ZERO(&cpuset);
        CPU_SET(pin_cpu[i % npin], &cpuset);
        int rc = pthread_attr_setaffinity_np(&attr, sizeof(cpuset), &cpuset);
        if (rc != 0) {
            fprintf(stderr, "Error fijando afinidad del hilo %d a la CPU %d (rc=%d)\n",
                    i, pin_cpu[i % npin], rc);
            return 1;
        }

        if (pthread_create(&tid[i], &attr, worker, &tdata[i]) != 0) {
            fprintf(stderr, "Error creando hilo %d\n", i);
            return 1;
        }
        pthread_attr_destroy(&attr);
    }
    for (int i = 0; i < num_threads; ++i)
        pthread_join(tid[i], NULL);

    /* ROI global: del primer hilo que arranca al ultimo que termina */
    uint64_t tmin = tdata[0].t0, tmax = tdata[0].t1, retries = 0;
    for (int i = 0; i < num_threads; ++i) {
        if (tdata[i].t0 < tmin) tmin = tdata[i].t0;
        if (tdata[i].t1 > tmax) tmax = tdata[i].t1;
        retries += tdata[i].retries;
    }
    double roi = (double)(tmax - tmin) / 1e9;

    /* Verificacion */
    uint64_t expected = (uint64_t)num_threads * (uint64_t)ops_per_thread;
    int ok = 1;
    for (int j = 0; j < num_bins; ++j) {
        if (version <= 3 || version == 6 || version == 7 || version == 9) {
            if ((uint64_t)bins[j] != (expected & 0xFFFFFFFFULL)) ok = 0;
        } else {
            float f;
            memcpy(&f, &bins[j], sizeof f);
            if (expected > (1u << 24)) {   // float ya no representa todos los enteros
                if (fabs((double)f - (double)expected) > 1e-3 * (double)expected) ok = 0;
            } else if ((uint64_t)f != expected) {
                ok = 0;
            }
        }
    }

    char rbuf[32] = "NA";
    if (count_retries) snprintf(rbuf, sizeof rbuf, "%lu", (unsigned long)retries);

    /* Nombre de la configuracion: v3 con ventana > 0 lleva +wN; las CAS con -l llevan +lrld */
    char vname[64];
    if (version == 3 && win > 0)
        snprintf(vname, sizeof vname, "%s+w%d", version_names[version], win);
    else if (first_lr)
        snprintf(vname, sizeof vname, "%s+lrld", version_names[version]);
    else
        snprintf(vname, sizeof vname, "%s", version_names[version]);

    fprintf(stderr, "[v%d %s] hilos=%d ops/hilo=%ld bins=%d pin=%s ROI=%.6f s retries=%s %s\n",
            version, vname, num_threads, ops_per_thread, num_bins, pin_spec,
            roi, rbuf, ok ? "OK" : "RESULTADO INCORRECTO");

    /* Linea parseable por run_bench.sh:
     * CSV,version,nombre,hilos,ops,bins,ventana,pin,roi_s,retries,ok */
    printf("CSV,%d,%s,%d,%ld,%d,%d,%s,%.9f,%s,%d\n",
           version, vname, num_threads, ops_per_thread, num_bins,
           win, pin_spec, roi, rbuf, ok);

    pthread_barrier_destroy(&barrier);
    free(bins);
    return ok ? 0 : 2;
}

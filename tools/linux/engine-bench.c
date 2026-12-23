/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Guest side of engine-bench.py: PID 1 of an initramfs. Each test isolates one cost of the engine.
   Prints "@B name" before a test and "@E name nanoseconds" after it, so the host can read its counters at both. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#define NOINLINE __attribute__((noinline))
static volatile uint64_t sink;
static long page;

static uint64_t ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}

static void pin(int cpu) {
    cpu_set_t s;
    CPU_ZERO(&s);
    CPU_SET(cpu, &s);
    sched_setaffinity(0, sizeof s, &s);
}

static void unpin(void) {
    cpu_set_t s;
    memset(&s, 0xff, sizeof s);
    sched_setaffinity(0, sizeof s, &s);
}

/* ---- translated user code ---- */

static NOINLINE uint64_t fib(uint64_t n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
static void t_calls(void) { sink = fib(36); }

static void t_loop(void) {
    uint64_t n = 600000000;
    __asm__ volatile("1: subs %0, %0, #1\n b.ne 1b" : "+r"(n)::"cc");
}

/* A byte-code interpreter: loads, a jump table, a store. */
static void t_interp(void) {
    static uint8_t code[4096];
    for (int i = 0; i < 4095; i++) code[i] = (uint8_t)((i * 2654435761u) >> 29) & 7;
    code[4095] = 8;
    static void *const op[] = {&&a, &&b, &&c, &&d, &&e, &&f, &&g, &&h, &&end};
    uint64_t st[4] = {1, 2, 3, 4};
    for (int r = 0; r < 12000; r++) {
        const uint8_t *p = code;
#define NEXT goto *op[*p++]
        NEXT;
    a: st[0] += st[1]; NEXT;
    b: st[1] ^= st[2]; NEXT;
    c: st[2] -= st[3]; NEXT;
    d: st[3] = st[0] >> 3; NEXT;
    e: st[1] += 7; NEXT;
    f: st[0] = st[0] * 3 + 1; NEXT;
    g: st[2] |= st[1]; NEXT;
    h: st[3] ^= st[0]; NEXT;
    end:;
    }
    sink = st[0] + st[1] + st[2] + st[3];
}

static int cmp(const void *a, const void *b) {
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return x < y ? -1 : x > y;
}
static void t_qsort(void) {
    enum { N = 1000000 };
    uint32_t *v = malloc(N * 4), x = 1;
    for (int r = 0; r < 3; r++) {
        for (int i = 0; i < N; i++) v[i] = x = x * 1664525u + 1013904223u;
        qsort(v, N, 4, cmp);
    }
    sink = v[N / 2];
    free(v);
}

/* Hash table of short strings: what most programs do between system calls. */
static void t_strings(void) {
    enum { N = 1 << 16 };
    static char *tab[N];
    char buf[64];
    uint64_t found = 0;
    for (int i = 0; i < N; i++) free(tab[i]), tab[i] = NULL;
    for (int i = 0; i < 400000; i++) {
        int n = snprintf(buf, sizeof buf, "key-%d-%x", i % 40000, (i % 40000) * 7);
        uint32_t h = 5381;
        for (int k = 0; k < n; k++) h = h * 33 ^ (uint8_t)buf[k];
        for (;; h++) {
            char **s = &tab[h & (N - 1)];
            if (!*s) { *s = strdup(buf); break; }
            if (!strcmp(*s, buf)) { found++; break; }
        }
    }
    sink = found;
}

/* Checks more than it times: the same work with the stack at every 16-byte step of a page, so its frames cross the page's
   end everywhere they can. */
static NOINLINE uint64_t stack_work(int n) {
    char b[200];
    uint32_t v[12];
    uint64_t h = 5381;
    for (int i = 0; i < 12; i++) v[i] = (uint32_t)(i * 2654435761u + (uint32_t)n);
    qsort(v, 12, 4, cmp);
    int len = snprintf(b, sizeof b, "%d %s %.6g %x %-12s| %llu %c", n, "stack", n * 1.25, v[3], "pad", (unsigned long long)v[7] * v[5], 'a' + n % 26);
    for (int i = 0; i < len; i++) h = h * 33 ^ (uint8_t)b[i];
    return h ^ (uint64_t)strtod(b, NULL);
}
static NOINLINE uint64_t stack_at(size_t off, int n) {
    volatile char *pad = __builtin_alloca(off + 16);
    pad[0] = 1;
    uint64_t h = stack_work(n);
    return h + pad[0] - 1;
}
static void t_stack(void) {
    static uint64_t want[8];
    for (int n = 0; n < 8; n++) want[n] = stack_work(n * 977);
    for (int r = 0; r < 4; r++)
        for (size_t off = 0; off < 40000; off += 16)
            for (int n = 0; n < 8; n++)
                if (stack_at(off, n * 977) != want[n]) { printf("@X stack: wrong at offset %zu\n", off); return; }
}

/* ---- memory ---- */

static void chase(size_t bytes, long steps) {
    size_t n = bytes / 64;
    uint64_t *m = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    uint32_t *perm = malloc(n * 4), x = 7;
    for (size_t i = 0; i < n; i++) perm[i] = (uint32_t)i;
    for (size_t i = n - 1; i > 0; i--) {
        x = x * 1664525u + 1013904223u;
        size_t j = ((uint64_t)x * i) >> 32;
        uint32_t t = perm[i];
        perm[i] = perm[j], perm[j] = t;
    }
    for (size_t i = 0; i < n; i++) m[(size_t)perm[i] * 8] = (uint64_t)&m[(size_t)perm[(i + 1) % n] * 8];
    uint64_t *p = m;
    for (long i = 0; i < steps; i++) p = (uint64_t *)*p;
    sink = (uint64_t)p;
    free(perm);
    munmap(m, bytes);
}
static void t_chase_l1(void) { chase(32 << 10, 200000000); }
static void t_chase_l2(void) { chase(4 << 20, 40000000); }
static void t_chase_big(void) { chase(384u << 20, 6000000); }

static void t_memcpy(void) {
    static uint8_t a[1 << 20], b[1 << 20];
    for (int i = 0; i < 12000; i++) {
        memcpy(a, b, sizeof a);
        __asm__ volatile("" ::"r"(a) : "memory");
    }
}
static void t_smallcpy(void) {
    static uint8_t a[4096], b[4096];
    for (int i = 0; i < 30000000; i++) {
        size_t n = 8 + (i * 37 & 63);
        void *(*volatile f)(void *, const void *, size_t) = memcpy;
        f(a + (i & 1023), b + (i * 7 & 1023), n);
    }
}
static void t_stream(void) { /* a sum loop the compiler cannot make vectors of */
    enum { N = 1 << 17 };
    static uint64_t v[N];
    uint64_t s = 0;
    for (int r = 0; r < 2500; r++)
        for (int i = 0; i < N; i++) {
            s = (s ^ v[i]) + (uint64_t)i;
            v[i] = s;
        }
    sink = s;
}
static void t_atomic(void) {
    static uint64_t v;
    for (int i = 0; i < 100000000; i++) __atomic_fetch_add(&v, 1, __ATOMIC_ACQ_REL);
}
static void t_unaligned(void) { /* accesses that run over a page's end */
    uint8_t *m = mmap(NULL, page * 4, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    memset(m, 1, page * 4);
    uint64_t s = 0;
    for (int i = 0; i < 1500000; i++) s += *(volatile uint64_t *)(m + page - 4), s += *(volatile uint64_t *)(m + page - 8);
    sink = s;
    munmap(m, page * 4);
}

/* ---- the kernel ---- */

static void t_syscall(void) {
    for (int i = 0; i < 4000000; i++) syscall(SYS_getppid);
}
static void t_clock(void) {
    uint64_t s = 0;
    for (int i = 0; i < 20000000; i++) s += ns();
    sink = s;
}
static void t_fault(void) { /* map, touch and unmap 64 pages */
    for (int i = 0; i < 6000; i++) {
        uint8_t *m = mmap(NULL, page * 64, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        madvise(m, page * 64, MADV_NOHUGEPAGE);
        for (int k = 0; k < 64; k++) m[page * k] = 1;
        munmap(m, page * 64);
    }
}
static void t_mprotect(void) {
    uint8_t *m = mmap(NULL, page * 256, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    madvise(m, page * 256, MADV_NOHUGEPAGE);
    memset(m, 1, page * 256);
    for (int i = 0; i < 20000; i++) {
        mprotect(m, page * 256, PROT_READ);
        mprotect(m, page * 256, PROT_READ | PROT_WRITE);
        m[page * (i & 255)] = 1;
    }
    munmap(m, page * 256);
}
static void t_file(void) { /* small reads and writes on tmpfs */
    int fd = open("/tmp/f", O_RDWR | O_CREAT | O_TRUNC, 0600);
    char buf[4096];
    memset(buf, 'x', sizeof buf);
    for (int i = 0; i < 256; i++) write(fd, buf, sizeof buf);
    for (int i = 0; i < 600000; i++) {
        pread(fd, buf, 1024, (i * 1024) & 0xfffff);
        if (!(i & 3)) pwrite(fd, buf, 512, (i * 512) & 0xfffff);
    }
    close(fd);
}
static void pingpong(int n, int cpu_a, int cpu_b) {
    int a[2], b[2];
    char c = 0;
    if (pipe(a) || pipe(b)) return;
    pid_t pid = fork();
    if (!pid) {
        pin(cpu_b);
        for (int i = 0; i < n; i++) {
            if (read(a[0], &c, 1) != 1) break;
            write(b[1], &c, 1);
        }
        _exit(0);
    }
    pin(cpu_a);
    for (int i = 0; i < n; i++) {
        write(a[1], &c, 1);
        if (read(b[0], &c, 1) != 1) break;
    }
    waitpid(pid, NULL, 0);
    for (int i = 0; i < 2; i++) close(a[i]), close(b[i]);
    unpin();
}
static void t_switch(void) { pingpong(300000, 0, 0); }
static void t_wake(void) { pingpong(30000, 0, 1); } /* each side sleeps in WFI until the other wakes it */

static void t_fork(void) {
    uint8_t *m = mmap(NULL, page * 128, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    memset(m, 1, page * 128);
    for (int i = 0; i < 4000; i++) {
        pid_t p = fork();
        if (!p) {
            for (int k = 0; k < 16; k++) m[page * k] = 2;
            _exit(0);
        }
        waitpid(p, NULL, 0);
    }
    munmap(m, page * 128);
}
static void t_exec(void) {
    for (int i = 0; i < 1500; i++) {
        pid_t p = fork();
        if (!p) {
            execl("/init", "init", "true", (char *)NULL);
            _exit(1);
        }
        waitpid(p, NULL, 0);
    }
}

static volatile sig_atomic_t hits;
static void on_sig(int s) { (void)s, hits++; }
static void t_signal(void) {
    signal(SIGUSR1, on_sig);
    pid_t me = getpid();
    for (int i = 0; i < 500000; i++) kill(me, SIGUSR1);
}

/* A guest JIT: write a small function, make it visible, call it a few times, again and again in the same pages. */
static void t_jit(void) {
    size_t sz = (size_t)page * 16;
    int fd = memfd_create("jit", 0);
    ftruncate(fd, (off_t)sz);
    uint32_t *w = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    uint32_t *x = mmap(NULL, sz, PROT_READ | PROT_EXEC, MAP_SHARED, fd, 0);
    uint64_t s = 0;
    for (int i = 0; i < 40000; i++) {
        size_t at = (size_t)(i % 1024) * 64;
        w[at + 0] = 0xd2800000u | (uint32_t)(i & 0xffff) << 5; /* movz x0, #i */
        w[at + 1] = 0x91000400u;                                 /* add x0, x0, #1 */
        w[at + 2] = 0xd65f03c0u;                                 /* ret */
        __builtin___clear_cache((char *)&x[at], (char *)&x[at + 3]);
        uint64_t (*f)(void) = (uint64_t (*)(void))&x[at];
        for (int k = 0; k < 20; k++) {
            uint64_t v = f();
            if (v != (uint64_t)(i & 0xffff) + 1) { printf("@X jit wrong value %lu at %d\n", v, i); return; }
            s += v;
        }
    }
    sink = s;
    munmap(w, sz), munmap(x, sz), close(fd);
}

/* ---- several CPUs ---- */

static int nthreads;
static void threads(void *(*fn)(void *)) {
    pthread_t t[8];
    for (long i = 0; i < nthreads; i++) pthread_create(&t[i], NULL, fn, (void *)i);
    for (int i = 0; i < nthreads; i++) pthread_join(t[i], NULL);
}
static void *w_fib(void *a) { return pin((int)(long)a), sink = fib(35), NULL; }
static void t_smp_calls(void) { threads(w_fib); }
static void *w_sys(void *a) {
    pin((int)(long)a);
    for (int i = 0; i < 2000000; i++) syscall(SYS_getppid);
    return NULL;
}
static void t_smp_syscall(void) { threads(w_sys); }
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t shared;
static void *w_mutex(void *a) {
    pin((int)(long)a);
    for (int i = 0; i < 300000; i++) {
        pthread_mutex_lock(&mu);
        shared++;
        pthread_mutex_unlock(&mu);
        for (volatile int k = 0; k < 40; k++) {}
    }
    return NULL;
}
static void t_smp_mutex(void) {
    shared = 0;
    threads(w_mutex);
    if (shared != (uint64_t)nthreads * 300000) printf("@X mutex count %lu\n", shared);
}
static void *w_fault(void *a) { /* every unmap must reach the other CPUs' TLBs */
    pin((int)(long)a);
    for (int i = 0; i < 1500; i++) {
        uint8_t *m = mmap(NULL, page * 64, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        madvise(m, page * 64, MADV_NOHUGEPAGE);
        for (int k = 0; k < 64; k++) m[page * k] = 1;
        munmap(m, page * 64);
    }
    return NULL;
}
static void t_smp_fault(void) { threads(w_fault); }
static void *w_fork(void *a) {
    pin((int)(long)a);
    for (int i = 0; i < 700; i++) {
        pid_t p = fork();
        if (!p) _exit(0);
        waitpid(p, NULL, 0);
    }
    return NULL;
}
static void t_smp_fork(void) { threads(w_fork); }

/* CPU 0 changes the protection of 1 MB and 4 MB while the other CPUs run user code of the same process. */
static _Atomic int shoot_stop;
static void *w_shoot(void *a) {
    pin((int)(long)a);
    if (a) {
        while (!shoot_stop) sink = fib(12);
        return NULL;
    }
    uint8_t *m = mmap(NULL, page * 256, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    madvise(m, page * 256, MADV_NOHUGEPAGE);
    memset(m, 1, page * 256);
    for (int i = 0; i < 4000; i++) {
        size_t n = i & 1 ? 256 : 64;
        mprotect(m, page * n, PROT_READ);
        mprotect(m, page * n, PROT_READ | PROT_WRITE);
    }
    munmap(m, page * 256);
    shoot_stop = 1;
    return NULL;
}
static void t_smp_shoot(void) { shoot_stop = 0, threads(w_shoot); }

static void t_idle(void) { sleep(5); }
static void t_sleep(void) { /* how late a 200 us sleep ends */
    uint64_t late = 0, worst = 0;
    enum { N = 2000 };
    struct timespec d = {0, 200000};
    for (int i = 0; i < N; i++) {
        uint64_t a = ns();
        nanosleep(&d, NULL);
        uint64_t l = ns() - a - 200000;
        late += l;
        if (l > worst) worst = l;
    }
    printf("@I sleep_late_us mean %.1f worst %.1f\n", late / 1000.0 / N, worst / 1000.0);
}

static const struct { const char *name; void (*fn)(void); int smp; } tests[] = {
    {"calls", t_calls, 0}, {"loop", t_loop, 0}, {"interp", t_interp, 0}, {"qsort", t_qsort, 0}, {"strings", t_strings, 0}, {"stack", t_stack, 0},
    {"chase_l1", t_chase_l1, 0}, {"chase_l2", t_chase_l2, 0}, {"chase_big", t_chase_big, 0}, {"stream", t_stream, 0},
    {"memcpy", t_memcpy, 0}, {"smallcpy", t_smallcpy, 0}, {"atomic", t_atomic, 0}, {"unaligned", t_unaligned, 0},
    {"syscall", t_syscall, 0}, {"clock", t_clock, 0}, {"fault", t_fault, 0}, {"mprotect", t_mprotect, 0}, {"file", t_file, 0},
    {"switch", t_switch, 0}, {"fork", t_fork, 0}, {"exec", t_exec, 0}, {"signal", t_signal, 0}, {"jit", t_jit, 0},
    {"wake", t_wake, 1}, {"smp_calls", t_smp_calls, 1}, {"smp_syscall", t_smp_syscall, 1}, {"smp_mutex", t_smp_mutex, 1},
    {"smp_fault", t_smp_fault, 1}, {"smp_shoot", t_smp_shoot, 1}, {"smp_fork", t_smp_fork, 1}, {"sleep", t_sleep, 0}, {"idle", t_idle, 0},
};

static int wanted(const char *list, const char *name) {
    size_t n = strlen(name);
    for (const char *p = list; p && *p;) {
        if (!strncmp(p, name, n) && (p[n] == ',' || p[n] <= ' ')) return 1;
        p = strchr(p, ',');
        if (p) p++;
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc > 1) return 0; /* the exec test runs this */
    page = sysconf(_SC_PAGESIZE);
    mkdir("/proc", 0755), mkdir("/tmp", 0755), mkdir("/sys", 0755);
    mount("proc", "/proc", "proc", 0, NULL);
    mount("tmpfs", "/tmp", "tmpfs", 0, NULL);
    char cmd[2048] = "";
    int fd = open("/proc/cmdline", O_RDONLY);
    if (fd >= 0) cmd[read(fd, cmd, sizeof cmd - 1)] = 0, close(fd);
    const char *only = strstr(cmd, "bench.only="), *r = strstr(cmd, "bench.rounds=");
    int rounds = r ? atoi(r + 13) : 3;
    if (only) only += 11;
    nthreads = (int)sysconf(_SC_NPROCESSORS_ONLN);
    if (nthreads > 8) nthreads = 8;
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("@I cpus %d page %ld\n", nthreads, page);
    for (int k = 0; k < rounds; k++)
        for (size_t i = 0; i < sizeof tests / sizeof tests[0]; i++) {
            if (only ? !wanted(only, tests[i].name) : tests[i].smp && nthreads < 2) continue;
            if (tests[i].smp && nthreads < 2) continue;
            if (!tests[i].smp) pin(0);
            printf("@B %s\n", tests[i].name);
            tcdrain(1);
            uint64_t t = ns();
            tests[i].fn();
            t = ns() - t;
            printf("@E %s %lu\n", tests[i].name, t);
            unpin();
        }
    printf("@DONE\n");
    tcdrain(1);
    reboot(RB_POWER_OFF);
    return 0;
}

/* SPDX-License-Identifier: GPL-2.0-or-later */
/* /.tux/secrets through the share server on a Unix socket, as tux-secrets in a Linux guest uses it,
   with the folder store that tuxvm uses. */
#include "secrets.h"
#include "share.h"

#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

static int failed;

static void check(const char *what, long got, long want) {
    if (got == want) return;
    fprintf(stderr, "FAIL %s: got %ld, want %ld\n", what, got, want);
    failed = 1;
}

int hv_vm_display(uint32_t *w, uint32_t *h, double *scale) { (void)w, (void)h, (void)scale; return 0; }

static char sock_path[64];
static char resp_body[256 * 1024];
static size_t resp_len;

/* One request on its own connection; returns the status and leaves the body in resp_body. */
static int request(const char *method, const char *target, const void *body, size_t len) {
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    strcpy(a.sun_path, sock_path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0 || connect(fd, (struct sockaddr *)&a, sizeof a) != 0) return -1;
    char head[512];
    int n = snprintf(head, sizeof head, "%s %s HTTP/1.1\r\nHost: 10.0.2.4\r\nContent-Length: %zu\r\nConnection: close\r\n\r\n", method, target, len);
    if (write(fd, head, (size_t)n) != n || (len && write(fd, body, len) != (ssize_t)len)) {
        close(fd);
        return -1;
    }
    static char resp[sizeof resp_body + 1024];
    size_t have = 0;
    ssize_t got;
    while (have < sizeof resp - 1 && (got = read(fd, resp + have, sizeof resp - 1 - have)) > 0) have += (size_t)got;
    resp[have] = 0;
    close(fd);
    int status = -1;
    sscanf(resp, "HTTP/1.1 %d", &status);
    char *end = strstr(resp, "\r\n\r\n");
    resp_len = end ? have - (size_t)(end + 4 - resp) : 0;
    memcpy(resp_body, end ? end + 4 : "", resp_len);
    resp_body[resp_len] = 0;
    return status;
}

static int req(const char *method, const char *target, const char *body) { return request(method, target, body, body ? strlen(body) : 0); }

/* A PUT body: base64 metadata, a newline, the secret. */
static int put(const char *id, const char *meta64, const void *secret, size_t n) {
    static char body[200 * 1024];
    size_t m = strlen(meta64);
    memcpy(body, meta64, m);
    body[m] = '\n';
    memcpy(body + m + 1, secret, n);
    char target[256];
    snprintf(target, sizeof target, "/.tux/secrets/items/%s", id);
    return request("PUT", target, body, m + 1 + n);
}

static int get(const char *id) {
    char target[256];
    snprintf(target, sizeof target, "/.tux/secrets/items/%s", id);
    return req("GET", target, NULL);
}

static void *lock_later(void *arg) {
    (void)arg;
    usleep(300 * 1000);
    hv_secrets_set_locked(1);
    return NULL;
}

/* How often an id starts a line of the last list. */
static int lines_of(const char *id) {
    int n = 0;
    for (const char *p = resp_body; p && *p; p = strchr(p, '\n'), p = p ? p + 1 : p)
        n += !strncmp(p, id, strlen(id)) && p[strlen(id)] == ' ';
    return n;
}

static int list(void) { return req("GET", "/.tux/secrets/items", NULL); }

static int del(const char *id) {
    char target[256];
    snprintf(target, sizeof target, "/.tux/secrets/items/%s", id);
    return req("DELETE", target, NULL);
}

static int says(const char *text) { return resp_len == strlen(text) && !memcmp(resp_body, text, resp_len); }

static unsigned long state_seq(void) {
    struct sockaddr_un sa = {.sun_family = AF_UNIX};
    strcpy(sa.sun_path, sock_path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    connect(fd, (struct sockaddr *)&sa, sizeof sa);
    const char *q = "GET /.tux/secrets/state HTTP/1.1\r\nConnection: close\r\n\r\n";
    write(fd, q, strlen(q));
    char r[1024] = {0};
    size_t have = 0;
    ssize_t got;
    while (have < sizeof r - 1 && (got = read(fd, r + have, sizeof r - 1 - have)) > 0) have += (size_t)got;
    close(fd);
    const char *h = strstr(r, "X-Tux-Seq: ");
    return h ? strtoul(h + strlen("X-Tux-Seq: "), NULL, 10) : 0;
}

static void write_shared(const HvSecretStore *all, const char *id, const char *meta, const char *secret) {
    check("a vault file", all->write(all->ctx, "vault", id, meta, strlen(meta), secret, strlen(secret)), HV_SECRET_OK);
}

/* The app's vault beside two machines' own items. */
static void vault_checks(const char *dir) {
    char own_dir[128], vault_dir[160];
    snprintf(own_dir, sizeof own_dir, "%s/own", dir);
    snprintf(vault_dir, sizeof vault_dir, "%s/all/vault", dir);
    HvSecretStore own, all, vault;
    char all_dir[128];
    snprintf(all_dir, sizeof all_dir, "%s/all", dir);
    hv_secrets_file_store(own_dir, &own);
    hv_secrets_file_store(all_dir, &all);
    write_shared(&all, "i.login.v1", "{}", "SHARED-ONE");
    write_shared(&all, "i.login.v2", "{}", "SHARED-TWO");
    check("the vault's folder", hv_secrets_file_vault(vault_dir, &vault), 0);
    check("a vault cannot be written", vault.write == NULL && vault.remove == NULL, 1);
    hv_secrets_set_store(&own);
    hv_secrets_set_scope("vault-a");
    hv_secrets_set_locked(0);
    check("own item of a", put("i.login.a1", "e30=", "OWN-A", 5), 201);

    check("no vault: list", list(), 200);
    check("no vault: only its own", lines_of("i.login.a1") == 1 && lines_of("i.login.v1") == 0, 1);
    check("no vault: no read", get("i.login.v1"), 404);

    unsigned long before = state_seq();
    hv_secrets_set_vault(&vault);
    check("the switch raises the number", state_seq() > before, 1);
    before = state_seq();
    hv_secrets_set_vault(&vault);
    check("the same again does not", state_seq() == before, 1);
    check("vault: list", list(), 200);
    check("vault: both", lines_of("i.login.a1") == 1 && lines_of("i.login.v1") == 1 && lines_of("i.login.v2") == 1, 1);
    check("vault: its own first", !strncmp(resp_body, "i.login.a1 ", 11), 1);
    check("vault: no secret in the list", strstr(resp_body, "SHARED") == NULL, 1);
    check("vault: read", get("i.login.v1"), 200);
    check("vault: its value", says("SHARED-ONE"), 1);

    /* Locked: the vault does not show at all, and the machine's own items list as before. */
    hv_secrets_set_locked(1);
    check("locked: list", list(), 200);
    check("locked: own items only", lines_of("i.login.a1") == 1 && lines_of("i.login.v1") == 0 && lines_of("i.login.v2") == 0, 1);
    check("locked: no read of the vault", get("i.login.v1"), 423);
    check("locked: no secret in the answer", strstr(resp_body, "SHARED") == NULL, 1);
    check("locked: no write", put("i.login.v1", "e30=", "x", 1), 423);
    check("locked: no delete", del("i.login.v1"), 423);
    hv_secrets_set_locked(0);

    /* The guest cannot change or delete an entry: a write makes the machine's own copy. */
    check("delete of an entry", del("i.login.v1"), 403);
    check("delete of an entry: it stays", get("i.login.v1") == 200 && says("SHARED-ONE"), 1);
    check("write over an entry", put("i.login.v1", "e30=", "CHANGED-BY-A", 12), 201);
    check("write over an entry: a reads its own", get("i.login.v1") == 200 && says("CHANGED-BY-A"), 1);
    list();
    check("write over an entry: one line", lines_of("i.login.v1"), 1);
    void *raw = NULL;
    size_t n = 0;
    check("write over an entry: the vault keeps its value", vault.read(vault.ctx, "vault-a", "i.login.v1", &raw, &n) == HV_SECRET_OK && n == 10 && !memcmp(raw, "SHARED-ONE", 10), 1);
    free(raw);

    /* Another machine: the shared entries with the vault's values, and nothing of the first machine. */
    hv_secrets_set_scope("vault-b");
    check("machine b: list", list(), 200);
    check("machine b: the vault, not a's item", lines_of("i.login.v1") == 1 && lines_of("i.login.v2") == 1 && lines_of("i.login.a1") == 0, 1);
    check("machine b: the vault's value", get("i.login.v1") == 200 && says("SHARED-ONE"), 1);
    check("machine b: not a's", get("i.login.a1"), 404);

    hv_secrets_set_scope("vault-a");
    before = state_seq();
    check("delete the copy", del("i.login.v1"), 204);
    check("delete the copy: the vault's value is back", get("i.login.v1") == 200 && says("SHARED-ONE"), 1);
    check("delete the copy: the guest hears of it", state_seq() > before, 1);
    before = state_seq();
    check("delete an own item", del("i.login.a1"), 204);
    check("delete an own item: it can have hidden an entry by its key", state_seq() > before, 1);
    before = state_seq();
    check("delete an unknown item", del("i.login.none"), 404);
    check("delete an entry again", del("i.login.v1"), 403);
    check("a refused delete is no news", state_seq() == before, 1);

    before = state_seq();
    hv_secrets_changed();
    check("an edit in the app raises the number", state_seq(), (long)before + 1);

    /* The vault's items do not count for the machine's limit, and a broken vault does not hide its own items. */
    check("own item again", put("i.login.a2", "e30=", "OWN-2", 5), 201);
    hv_secrets_set_vault(NULL);
    check("no vault: an own item", put("i.login.a3", "e30=", "x", 1), 201);
    before = state_seq();
    check("no vault: a delete", del("i.login.a3"), 204);
    check("no vault: a delete is no news", state_seq() == before, 1);
    HvSecretStore broken = {NULL, own.list, own.read, NULL, NULL};
    broken.ctx = all.ctx; /* its folder for this machine does not exist */
    hv_secrets_set_vault(&broken);
    check("a broken vault: list", list(), 200);
    check("a broken vault: own items", lines_of("i.login.a2"), 1);
    hv_secrets_set_vault(NULL);
    check("the switch is off: no entry", list() == 200 && lines_of("i.login.v2") == 0, 1);
    check("the switch is off: no read", get("i.login.v2"), 404);
    hv_secrets_set_store(NULL);
    hv_secrets_set_scope(NULL);
    hv_secrets_set_locked(1);
}

int main(void) {
    char dir[] = "/tmp/tux-secrets-XXXXXX";
    if (!mkdtemp(dir)) return 1;
    char store_dir[128], share_path[64];
    snprintf(share_path, sizeof share_path, "%s/s", dir);
    snprintf(store_dir, sizeof store_dir, "%s/store", dir);
    check("the share server starts", hv_share_start(dir, share_path), 0);

    /* The wallet has its own socket (port HV_SHARE_SECRETS_PORT in the guest), so the guest can keep that port
       to one user; port 80's socket does not serve it, and the wallet's serves nothing else. */
    check("the wallet's socket name", hv_share_secrets_socket(share_path, sock_path, sizeof sock_path), 0);
    check("the wallet's socket is not port 80's", strcmp(share_path, sock_path) != 0, 1);
    hv_secrets_set_locked(0);
    {
        HvSecretStore early;
        char early_dir[128];
        snprintf(early_dir, sizeof early_dir, "%s/early", dir);
        hv_secrets_file_store(early_dir, &early);
        hv_secrets_set_store(&early);
        hv_secrets_set_scope("machine-a");
        check("the wallet's socket: state", req("GET", "/.tux/secrets/state", NULL), 200);
        check("the wallet's socket: no clipboard", req("PUT", "/.tux/clipboard", "x"), 404);
        check("the wallet's socket: no folder", req("GET", "/", NULL), 404);
        check("the wallet's socket: no other /.tux/", req("GET", "/.tux/status", NULL), 404);
        snprintf(sock_path, sizeof sock_path, "%s", share_path);
        check("port 80: no wallet state", req("GET", "/.tux/secrets/state", NULL), 404);
        check("port 80: no wallet items", req("GET", "/.tux/secrets/items", NULL), 404);
        check("port 80: no wallet write", put("login.0", "", "x", 1), 404);
        check("port 80: the clipboard", req("PUT", "/.tux/clipboard", "x"), 204);
        free(hv_share_take_clipboard());
        hv_share_secrets_socket(share_path, sock_path, sizeof sock_path);
        hv_secrets_set_store(NULL);
        hv_secrets_set_scope(NULL);
        hv_secrets_set_locked(1);
    }

    vault_checks(dir);

    check("no store: no endpoint", req("GET", "/.tux/secrets/state", NULL), 404);
    HvSecretStore store;
    check("the folder store", hv_secrets_file_store(store_dir, &store), 0);
    hv_secrets_set_store(&store);
    check("no machine: no endpoint", req("GET", "/.tux/secrets/items", NULL), 404);
    check("a bad machine id", hv_secrets_set_scope("../other"), -1);
    check("a bad machine id: no endpoint", req("GET", "/.tux/secrets/state", NULL), 404);
    check("machine a", hv_secrets_set_scope("machine-a"), 0);

    /* Locked at the start: metadata only. */
    check("starts locked", hv_secrets_locked(), 1);
    check("state: status", req("GET", "/.tux/secrets/state", NULL), 200);
    check("state: locked", !strcmp(resp_body, "locked\n"), 1);
    check("locked: list works", req("GET", "/.tux/secrets/items", NULL), 200);
    check("locked: list is empty", (long)resp_len, 0);
    check("locked: no write", put("login.1", "e30=", "pw", 2), 423);
    check("locked: no read", get("login.1"), 423);
    check("locked: no delete", req("DELETE", "/.tux/secrets/items/login.1", NULL), 423);
    char none[256];
    snprintf(none, sizeof none, "%s/machine-a/login.1", store_dir);
    check("locked: nothing on disk", access(none, F_OK), -1);

    hv_secrets_set_locked(0);
    check("unlocked state", req("GET", "/.tux/secrets/state", NULL), 200);
    check("unlocked state: text", !strcmp(resp_body, "unlocked\n"), 1);

    /* A secret with a NUL, newlines and every byte value round-trips. */
    unsigned char value[300];
    for (int k = 0; k < 300; k++) value[k] = (unsigned char)(k * 7);
    value[0] = 0, value[1] = '\n';
    check("write: created", put("login.1", "eyJsYWJlbCI6IkEifQ==", value, sizeof value), 201);
    check("write again: replaced", put("login.1", "eyJsYWJlbCI6IkEifQ==", value, sizeof value), 204);
    check("read: status", get("login.1"), 200);
    check("read: length", (long)resp_len, sizeof value);
    check("read: bytes", !memcmp(resp_body, value, sizeof value), 1);
    check("an empty secret", put("login.2", "", "", 0), 201);
    check("an empty secret: read", get("login.2"), 200);
    check("an empty secret: length", (long)resp_len, 0);
    check("list", req("GET", "/.tux/secrets/items", NULL), 200);
    check("list: metadata, not the secret",
          strstr(resp_body, "login.1 eyJsYWJlbCI6IkEifQ==\n") != NULL && strstr(resp_body, "login.2 \n") != NULL, 1);

    /* Locked with items: the list gives every id and its metadata, and no secret. */
    check("a marked secret", put("login.m", "eyJsYWJlbCI6Ik0ifQ==", "SECRET-MARKER-42", 16), 201);
    hv_secrets_set_locked(1);
    check("locked list with items", req("GET", "/.tux/secrets/items", NULL), 200);
    check("locked list: ids and metadata",
          strstr(resp_body, "login.1 eyJsYWJlbCI6IkEifQ==\n") && strstr(resp_body, "login.2 \n") && strstr(resp_body, "login.m eyJsYWJlbCI6Ik0ifQ==\n"), 1);
    check("locked list: three lines", (long)(strchr(resp_body, '\n') && strchr(strchr(strchr(resp_body, '\n') + 1, '\n') + 1, '\n')
                                            && !strchr(strchr(strchr(strchr(resp_body, '\n') + 1, '\n') + 1, '\n') + 1, '\n')), 1);
    check("locked list: no secret", strstr(resp_body, "SECRET-MARKER") == NULL && strstr(resp_body, "U0VDUkVULU1BUktFUi00Mg") == NULL &&
                                        memmem(resp_body, resp_len, value + 2, 40) == NULL, 1);
    check("locked: the marked secret stays", get("login.m"), 423);
    check("locked: no secret in the answer", strstr(resp_body, "SECRET") == NULL, 1);
    hv_secrets_set_locked(0);
    check("the marked secret: delete", req("DELETE", "/.tux/secrets/items/login.m", NULL), 204);

    char path[256];
    struct stat st;
    snprintf(path, sizeof path, "%s/machine-a/login.1", store_dir);
    check("on disk under the machine", stat(path, &st), 0);
    check("only the owner reads it", st.st_mode & 0777, 0600);

    /* Each machine sees only its own items. */
    check("machine b", hv_secrets_set_scope("machine-b"), 0);
    check("machine b: list", req("GET", "/.tux/secrets/items", NULL), 200);
    check("machine b: sees nothing of a", (long)resp_len, 0);
    check("machine b: cannot read a's item", get("login.1"), 404);
    check("machine b: its own item", put("login.1", "", "b", 1), 201);
    check("machine a again", hv_secrets_set_scope("machine-a"), 0);
    check("machine a: its value stays", get("login.1"), 200);
    check("machine a: its value stays: bytes", resp_len == sizeof value && !memcmp(resp_body, value, sizeof value), 1);

    /* Bad input. */
    static const char *const bad_ids[] = {"..", ".hidden", "a%2Fb", "a b", "%00", "a/b"};
    for (size_t k = 0; k < sizeof bad_ids / sizeof *bad_ids; k++) {
        char target[128];
        snprintf(target, sizeof target, "/.tux/secrets/items/%s", bad_ids[k]);
        int status = req("GET", target, NULL);
        check("a bad id is refused", status == 400 || status == 404, 1);
    }
    char long_id[80];
    memset(long_id, 'x', 65);
    long_id[65] = 0;
    check("an id over 64 characters", put(long_id, "", "x", 1), 400);
    long_id[64] = 0;
    check("an id of 64 characters", put(long_id, "", "x", 1), 201);
    check("no newline after the metadata", req("PUT", "/.tux/secrets/items/login.3", "e30="), 400);
    check("metadata that is not base64", put("login.3", "e30", "x", 1), 400);
    check("metadata with a bad character", put("login.3", "e3*=", "x", 1), 400);
    check("padding in the middle", put("login.3", "e3==e30=", "x", 1), 400);
    static char big[HV_SECRET_VALUE_MAX + 1];
    check("a secret of 64 KB", put("login.3", "", big, HV_SECRET_VALUE_MAX), 201);
    check("a secret over 64 KB", put("login.4", "", big, HV_SECRET_VALUE_MAX + 1), 413);
    static char meta64[HV_SECRET_META_MAX * 2];
    memset(meta64, 'A', (HV_SECRET_META_MAX + 3) / 3 * 4 + 4);
    meta64[(HV_SECRET_META_MAX + 3) / 3 * 4 + 4] = 0;
    check("metadata over 16 KB", put("login.4", meta64, "x", 1), 413);
    check("the refused items are not there", get("login.4"), 404);
    check("POST is not served", req("POST", "/.tux/secrets/items/login.1", ""), 405);
    check("PUT on the list", req("PUT", "/.tux/secrets/items", ""), 405);
    check("PUT on the state", req("PUT", "/.tux/secrets/state", ""), 405);
    check("an unknown path", req("GET", "/.tux/secrets/other", NULL), 404);

    /* Delete. */
    check("delete", req("DELETE", "/.tux/secrets/items/login.2", NULL), 204);
    check("delete again", req("DELETE", "/.tux/secrets/items/login.2", NULL), 404);
    check("deleted: read", get("login.2"), 404);

    /* At most HV_SECRET_ITEMS_MAX items for each machine; a replace is still allowed when full. */
    check("machine c", hv_secrets_set_scope("machine-c"), 0);
    int created = 0;
    for (int k = 0; k < HV_SECRET_ITEMS_MAX; k++) {
        char id[32];
        snprintf(id, sizeof id, "i.%d", k);
        created += put(id, "", "x", 1) == 201;
    }
    check("fill to the limit", created, HV_SECRET_ITEMS_MAX);
    check("one more is refused", put("i.extra", "", "x", 1), 507);
    check("a replace when full", put("i.0", "", "y", 1), 204);
    check("machine a is not full", hv_secrets_set_scope("machine-a"), 0);
    check("machine a: a new item", put("login.5", "", "x", 1), 201);

    /* A long poll ends when the state changes. */
    pthread_t t;
    pthread_create(&t, NULL, lock_later, NULL);
    struct timeval a, b;
    gettimeofday(&a, NULL);
    char target[64];
    unsigned long since = state_seq();
    snprintf(target, sizeof target, "/.tux/secrets/state?since=%lu", since);
    check("long poll: status", req("GET", target, NULL), 200);
    gettimeofday(&b, NULL);
    long ms = (b.tv_sec - a.tv_sec) * 1000 + (b.tv_usec - a.tv_usec) / 1000;
    check("long poll: locked", !strcmp(resp_body, "locked\n"), 1);
    check("long poll: waited for the change", ms >= 200 && ms < 5000, 1);
    pthread_join(t, NULL);
    check("locked again: no read", get("login.1"), 423);

    /* An unlock with a limit ends by itself, and a waiting guest hears of it. */
    hv_secrets_set_deadline(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + 400000000u);
    hv_secrets_set_locked(0);
    check("deadline: open before it", get("login.1"), 200);
    snprintf(target, sizeof target, "/.tux/secrets/state?since=%lu", state_seq());
    gettimeofday(&a, NULL);
    check("deadline: long poll", req("GET", target, NULL), 200);
    gettimeofday(&b, NULL);
    ms = (b.tv_sec - a.tv_sec) * 1000 + (b.tv_usec - a.tv_usec) / 1000;
    check("deadline: the poll says locked", !strcmp(resp_body, "locked\n"), 1);
    check("deadline: in time", ms >= 200 && ms < 3000, 1);
    check("deadline: no read after it", get("login.1"), 423);
    check("deadline: locked", hv_secrets_locked(), 1);
    hv_secrets_set_locked(0);
    check("deadline: an old limit still holds", hv_secrets_locked(), 1);
    hv_secrets_set_deadline(0);
    hv_secrets_set_locked(0);
    check("no deadline: open", get("login.1"), 200);

    /* 1Password's approval: the vault shown, unlocked, and the switch on. All three. */
    const char *ask = "/.tux/secrets/approve/1password";
    for (int k = 0; k < 8; k++) {
        HvSecretStore v;
        if (k & 1) {
            if (hv_secrets_file_vault(dir, &v) != 0) return 1;
            hv_secrets_set_vault(&v);
        } else {
            hv_secrets_set_vault(NULL);
        }
        hv_secrets_set_locked(!(k & 2));
        hv_secrets_set_approves(k & 4);
        char what[64];
        snprintf(what, sizeof what, "approve: vault %d, unlocked %d, switch %d", k & 1, !!(k & 2), !!(k & 4));
        check(what, req("GET", ask, NULL), k == 7 ? 200 : 403);
    }
    check("approve: yes", !strcmp(resp_body, "yes\n"), 1);
    check("approve: only GET", req("DELETE", ask, NULL), 405);
    hv_secrets_set_deadline(1); /* long ago */
    check("approve: not after the limit", req("GET", ask, NULL), 403);
    hv_secrets_set_deadline(0);
    hv_secrets_set_vault(NULL);
    hv_secrets_set_approves(0);

    check("no machine", hv_secrets_set_scope(NULL), 0);
    check("no machine: no approval", req("GET", ask, NULL), 404);
    check("no machine: no endpoint", req("GET", "/.tux/secrets/items", NULL), 404);

    unlink(sock_path);
    unlink(share_path);
    char cmd[256];
    snprintf(cmd, sizeof cmd, "rm -rf '%s'", dir);
    if (system(cmd) != 0) fprintf(stderr, "could not remove %s\n", dir);
    if (!failed) printf("test_secrets: ok\n");
    return failed;
}

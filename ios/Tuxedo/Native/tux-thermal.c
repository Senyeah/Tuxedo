/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "tux-thermal.h"

#include <CoreFoundation/CoreFoundation.h>
#include <ctype.h>
#include <dlfcn.h>
#include <errno.h>
#include <limits.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/sysctl.h>

#define NONE INT_MIN

static void fail(char *dst, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(dst, TUX_THERMAL_ERR, fmt, ap);
    va_end(ap);
}

static int number(CFTypeRef v, double *out) {
    if (!v || CFGetTypeID(v) != CFNumberGetTypeID()) return 0;
    return CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, out);
}

/* ---- the Darwin notify key and libSystem's level ---- */

static void probe_notify(TuxThermalReport *r) {
    uint32_t (*reg)(const char *, int *) = (uint32_t (*)(const char *, int *))dlsym(RTLD_DEFAULT, "notify_register_check");
    uint32_t (*get)(int, uint64_t *) = (uint32_t (*)(int, uint64_t *))dlsym(RTLD_DEFAULT, "notify_get_state");
    uint32_t (*cancel)(int) = (uint32_t (*)(int))dlsym(RTLD_DEFAULT, "notify_cancel");
    if (!reg || !get) {
        fail(r->notify_err, "symbol missing (%s)", !reg ? "notify_register_check" : "notify_get_state");
        return;
    }
    int token = -1;
    uint32_t rc = reg("com.apple.system.thermalpressurelevel", &token);
    if (rc != 0) {
        fail(r->notify_err, "notify_register_check status %u", rc);
        return;
    }
    uint64_t state = 0;
    rc = get(token, &state);
    if (cancel) cancel(token);
    if (rc != 0) {
        fail(r->notify_err, "notify_get_state status %u", rc);
        return;
    }
    r->notify_ok = 1; r->notify_level = state;
}

static void probe_oslevel(TuxThermalReport *r) {
    int (*level)(void) = (int (*)(void))dlsym(RTLD_DEFAULT, "OSThermalNotificationCurrentLevel");
    if (!level) {
        fail(r->oslevel_err, "symbol missing (OSThermalNotificationCurrentLevel)");
        return;
    }
    int v = level();
    if (v < 0) {
        fail(r->oslevel_err, "returned %d", v);
        return;
    }
    r->oslevel_ok = 1; r->oslevel = v;
}

/* ---- IOKit ---- */

typedef uint32_t io_t;

static void *iokit(char *err) {
    static void *h;
    if (!h) h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!h) {
        const char *e = dlerror();
        fail(err, "dlopen IOKit failed (%s)", e ? e : "no reason");
    }
    return h;
}

/* Temperature in the dictionary, or one level down in BatteryData (the Mac's layout moved between releases). */
static int find_temperature(CFDictionaryRef d, double *centi) {
    if (!d || CFGetTypeID(d) != CFDictionaryGetTypeID()) return 0;
    if (number(CFDictionaryGetValue(d, CFSTR("Temperature")), centi)) return 1;
    CFTypeRef inner = CFDictionaryGetValue(d, CFSTR("BatteryData"));
    return inner && CFGetTypeID(inner) == CFDictionaryGetTypeID() && number(CFDictionaryGetValue(inner, CFSTR("Temperature")), centi);
}

static void probe_battery(TuxThermalReport *r) {
    void *h = iokit(r->battery_err);
    if (!h) return;
    CFMutableDictionaryRef (*matching)(const char *) = (CFMutableDictionaryRef (*)(const char *))dlsym(h, "IOServiceMatching");
    io_t (*get)(uint32_t, CFDictionaryRef) = (io_t(*)(uint32_t, CFDictionaryRef))dlsym(h, "IOServiceGetMatchingService");
    CFTypeRef (*prop)(io_t, CFStringRef, CFAllocatorRef, uint32_t) =
        (CFTypeRef(*)(io_t, CFStringRef, CFAllocatorRef, uint32_t))dlsym(h, "IORegistryEntryCreateCFProperty");
    int (*release)(io_t) = (int (*)(io_t))dlsym(h, "IOObjectRelease");
    if (!matching || !get || !prop || !release) {
        fail(r->battery_err, "symbol missing (%s)", !matching ? "IOServiceMatching" : !get ? "IOServiceGetMatchingService" : !prop ? "IORegistryEntryCreateCFProperty" : "IOObjectRelease");
        return;
    }
    static const char *const classes[] = {"AppleSmartBattery", "IOPMPowerSource"};
    char seen[TUX_THERMAL_ERR] = "";
    for (int i = 0; i < 2; i++) {
        CFMutableDictionaryRef m = matching(classes[i]);
        if (!m) {
            snprintf(seen + strlen(seen), sizeof seen - strlen(seen), "%s no matching dictionary; ", classes[i]);
            continue;
        }
        io_t svc = get(0, m); /* consumes m; 0 is the default main port */
        if (!svc) {
            snprintf(seen + strlen(seen), sizeof seen - strlen(seen), "%s service not found; ", classes[i]);
            continue;
        }
        double v = 0;
        CFTypeRef t = prop(svc, CFSTR("Temperature"), kCFAllocatorDefault, 0);
        int ok = number(t, &v);
        if (t) CFRelease(t);
        if (!ok) {
            CFTypeRef bd = prop(svc, CFSTR("BatteryData"), kCFAllocatorDefault, 0);
            ok = bd && find_temperature((CFDictionaryRef)bd, &v);
            if (bd) CFRelease(bd);
        }
        release(svc);
        if (ok) {
            r->battery_ok = 1; r->battery_c = v / 100.0;
            snprintf(r->battery_class, sizeof r->battery_class, "%s", classes[i]);
            return;
        }
        snprintf(seen + strlen(seen), sizeof seen - strlen(seen), "%s property nil; ", classes[i]);
    }
    if (strlen(seen) >= 2) seen[strlen(seen) - 2] = 0;
    fail(r->battery_err, "%s", seen);
}

static void probe_iops(TuxThermalReport *r) {
    void *h = iokit(r->iops_err);
    if (!h) return;
    CFTypeRef (*info)(void) = (CFTypeRef(*)(void))dlsym(h, "IOPSCopyPowerSourcesInfo");
    CFArrayRef (*list)(CFTypeRef) = (CFArrayRef(*)(CFTypeRef))dlsym(h, "IOPSCopyPowerSourcesList");
    CFDictionaryRef (*desc)(CFTypeRef, CFTypeRef) = (CFDictionaryRef(*)(CFTypeRef, CFTypeRef))dlsym(h, "IOPSGetPowerSourceDescription");
    if (!info || !list || !desc) {
        fail(r->iops_err, "symbol missing (%s)", !info ? "IOPSCopyPowerSourcesInfo" : !list ? "IOPSCopyPowerSourcesList" : "IOPSGetPowerSourceDescription");
        return;
    }
    CFTypeRef blob = info();
    if (!blob) {
        fail(r->iops_err, "IOPSCopyPowerSourcesInfo returned nil");
        return;
    }
    CFArrayRef sources = list(blob);
    if (!sources || CFArrayGetCount(sources) == 0) {
        fail(r->iops_err, "no power sources");
    } else {
        int found = 0;
        for (CFIndex i = 0; i < CFArrayGetCount(sources) && !found; i++) {
            CFDictionaryRef d = desc(blob, CFArrayGetValueAtIndex(sources, i));
            double v;
            if (d && number(CFDictionaryGetValue(d, CFSTR("Temperature")), &v)) {
                r->iops_ok = 1; r->iops_c = v > 200 ? v / 100.0 : v; /* degrees on a Mac, 0.01 degrees if it is big */
                found = 1;
            }
        }
        if (!found) fail(r->iops_err, "%ld power source(s), no Temperature key", (long)CFArrayGetCount(sources));
    }
    if (sources) CFRelease(sources);
    CFRelease(blob);
}

/* ---- the HID event system ---- */

static void probe_hid(TuxThermalReport *r) {
    void *h = iokit(r->hid_err);
    if (!h) return;
    CFTypeRef (*create)(CFAllocatorRef) = (CFTypeRef(*)(CFAllocatorRef))dlsym(h, "IOHIDEventSystemClientCreate");
    void (*set_matching)(CFTypeRef, CFDictionaryRef) = (void (*)(CFTypeRef, CFDictionaryRef))dlsym(h, "IOHIDEventSystemClientSetMatching");
    CFArrayRef (*services)(CFTypeRef) = (CFArrayRef(*)(CFTypeRef))dlsym(h, "IOHIDEventSystemClientCopyServices");
    CFTypeRef (*sprop)(CFTypeRef, CFStringRef) = (CFTypeRef(*)(CFTypeRef, CFStringRef))dlsym(h, "IOHIDServiceClientCopyProperty");
    CFTypeRef (*event)(CFTypeRef, int64_t, int32_t, int64_t) = (CFTypeRef(*)(CFTypeRef, int64_t, int32_t, int64_t))dlsym(h, "IOHIDServiceClientCopyEvent");
    double (*fval)(CFTypeRef, int32_t) = (double (*)(CFTypeRef, int32_t))dlsym(h, "IOHIDEventGetFloatValue");
    if (!create || !set_matching || !services || !event || !fval) {
        fail(r->hid_err, "symbol missing (%s)", !create ? "IOHIDEventSystemClientCreate" : !set_matching ? "IOHIDEventSystemClientSetMatching" : !services ? "IOHIDEventSystemClientCopyServices" : !event ? "IOHIDServiceClientCopyEvent" : "IOHIDEventGetFloatValue");
        return;
    }
    CFTypeRef client = create(kCFAllocatorDefault);
    if (!client) {
        fail(r->hid_err, "IOHIDEventSystemClientCreate returned nil");
        return;
    }
    int page = 0xff00, usage = 5;
    CFNumberRef np = CFNumberCreate(NULL, kCFNumberIntType, &page), nu = CFNumberCreate(NULL, kCFNumberIntType, &usage);
    const void *keys[2] = {CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage")}, *vals[2] = {np, nu};
    CFDictionaryRef match = CFDictionaryCreate(NULL, keys, vals, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    set_matching(client, match);
    CFRelease(match);
    CFRelease(np);
    CFRelease(nu);
    CFArrayRef list = services(client);
    if (!list) {
        fail(r->hid_err, "CopyServices returned nil");
    } else {
        r->hid_services = (int)CFArrayGetCount(list);
        for (CFIndex i = 0; i < CFArrayGetCount(list) && r->hid_count < TUX_THERMAL_HID_MAX; i++) {
            CFTypeRef svc = CFArrayGetValueAtIndex(list, i);
            CFTypeRef ev = event(svc, 15 /* kIOHIDEventTypeTemperature */, 0, 0);
            if (!ev) continue;
            TuxThermalSensor *s = &r->hid[r->hid_count];
            s->celsius = fval(ev, 15 << 16); /* IOHIDEventFieldBase(temperature) is the level */
            CFRelease(ev);
            snprintf(s->name, sizeof s->name, "sensor%ld", (long)i);
            CFTypeRef name = sprop ? sprop(svc, CFSTR("Product")) : NULL;
            if (name && CFGetTypeID(name) == CFStringGetTypeID()) CFStringGetCString((CFStringRef)name, s->name, sizeof s->name, kCFStringEncodingUTF8);
            if (name) CFRelease(name);
            r->hid_count++;
        }
        if (r->hid_services == 0) fail(r->hid_err, "no services");
        else if (r->hid_count == 0) fail(r->hid_err, "%d service(s), no events", r->hid_services);
        else r->hid_ok = 1;
        CFRelease(list);
    }
    CFRelease(client); /* after the services: they die with it */
}

/* ---- sysctl ---- */

static void probe_sysctl(TuxThermalReport *r) {
    static const char *const names[] = {"machdep.xcpm.cpu_thermal_level", "machdep.xcpm.gpu_thermal_level",
                                        "machdep.xcpm.io_thermal_level", "kern.thermalstate", "hw.thermalstate"};
    size_t n = 0;
    for (size_t i = 0; i < sizeof names / sizeof *names && n + 48 < sizeof r->sysctl_note; i++) {
        int v = 0;
        size_t len = sizeof v;
        int rc = sysctlbyname(names[i], &v, &len, NULL, 0);
        if (rc == 0) n += (size_t)snprintf(r->sysctl_note + n, sizeof r->sysctl_note - n, "%s%s=%d", n ? " " : "", names[i], v);
        else n += (size_t)snprintf(r->sysctl_note + n, sizeof r->sysctl_note - n, "%s%s=%s", n ? " " : "", names[i], strerror(errno));
    }
}

void tux_thermal_probe(TuxThermalReport *r) {
    memset(r, 0, sizeof *r);
    probe_notify(r);
    probe_oslevel(r);
    probe_battery(r);
    probe_iops(r);
    probe_hid(r);
    probe_sysctl(r);
}

/* ---- the log line ---- */

static size_t put(char *buf, size_t cap, size_t n, const char *fmt, ...) {
    if (n >= cap) return n;
    va_list ap;
    va_start(ap, fmt);
    int w = vsnprintf(buf + n, cap - n, fmt, ap);
    va_end(ap);
    return w < 0 ? n : n + (size_t)w;
}

void tux_thermal_format(const TuxThermalReport *r, char *buf, size_t cap) {
    size_t n = 0;
    if (cap == 0) return;
    buf[0] = 0;
    if (r->notify_ok) n = put(buf, cap, n, "notify thermalpressurelevel=%llu", r->notify_level);
    else n = put(buf, cap, n, "notify thermalpressurelevel FAIL %s", r->notify_err);
    if (r->oslevel_ok) n = put(buf, cap, n, " | OSThermalNotificationCurrentLevel=%d", r->oslevel);
    else n = put(buf, cap, n, " | OSThermalNotificationCurrentLevel FAIL %s", r->oslevel_err);
    if (r->battery_ok) n = put(buf, cap, n, " | IOKit %s Temperature=%.2fC", r->battery_class, r->battery_c);
    else n = put(buf, cap, n, " | IOKit battery FAIL %s", r->battery_err);
    if (r->iops_ok) n = put(buf, cap, n, " | IOPS Temperature=%.2fC", r->iops_c);
    else n = put(buf, cap, n, " | IOPS FAIL %s", r->iops_err);
    if (r->hid_ok) {
        n = put(buf, cap, n, " | HID %d sensors:", r->hid_count);
        for (int i = 0; i < r->hid_count; i++) n = put(buf, cap, n, " %s=%.1f", r->hid[i].name, r->hid[i].celsius);
    } else {
        n = put(buf, cap, n, " | HID FAIL %s", r->hid_err);
    }
    put(buf, cap, n, " | sysctl %s", r->sysctl_note);
}

/* ---- the best degrees ---- */

static int ci_has(const char *s, const char *needle) {
    size_t nl = strlen(needle);
    for (; *s; s++) {
        size_t i = 0;
        while (i < nl && s[i] && tolower((unsigned char)s[i]) == needle[i]) i++;
        if (i == nl) return 1;
    }
    return 0;
}

static int sane(double c) { return c > -20 && c < 120; }
static int centi(double c) { return (int)(c * 100 + (c < 0 ? -0.5 : 0.5)); }

void tux_thermal_pick(const TuxThermalReport *r, int out[3]) {
    out[0] = out[1] = out[2] = NONE;
    if (r->battery_ok && sane(r->battery_c)) out[0] = centi(r->battery_c);
    else if (r->iops_ok && sane(r->iops_c)) out[0] = centi(r->iops_c);
    double soc = -1000, skin = -1000, bat = -1000;
    for (int i = 0; r->hid_ok && i < r->hid_count; i++) {
        const TuxThermalSensor *s = &r->hid[i];
        if (!sane(s->celsius)) continue;
        if (ci_has(s->name, "tdie") || ci_has(s->name, "soc")) soc = s->celsius > soc ? s->celsius : soc;
        if (ci_has(s->name, "skin")) skin = s->celsius > skin ? s->celsius : skin;
        if (ci_has(s->name, "battery")) bat = s->celsius > bat ? s->celsius : bat;
    }
    if (out[0] == NONE && bat > -1000) out[0] = centi(bat);
    if (soc > -1000) out[1] = centi(soc);
    if (skin > -1000) out[2] = centi(skin);
}

void tux_thermal_hold_init(TuxThermalHold *h) {
    for (int i = 0; i < 3; i++) {
        h->last[i] = NONE;
        h->misses[i] = 0;
    }
}

void tux_thermal_hold(TuxThermalHold *h, const int fresh[3], int out[3]) {
    for (int i = 0; i < 3; i++) {
        if (fresh[i] != NONE) {
            h->last[i] = fresh[i];
            h->misses[i] = 0;
        }
        else if (h->last[i] != NONE && ++h->misses[i] > TUX_THERMAL_HOLD_MISSES) h->last[i] = NONE;
        out[i] = h->last[i];
    }
}

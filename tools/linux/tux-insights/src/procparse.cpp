// SPDX-License-Identifier: GPL-2.0-or-later
#include "procparse.h"

#include <cstdlib>
#include <cstring>

namespace ins {

namespace {

struct Cur {
    const char *p;
    const char *e;
    explicit Cur(const QByteArray &d) : p(d.constData()), e(d.constData() + d.size()) {}
    Cur(const char *a, int n) : p(a), e(a + n) {}
    bool end() const { return p >= e; }
    bool eol() const { return p >= e || *p == '\n'; }
    void sp() { while (p < e && (*p == ' ' || *p == '\t')) ++p; }
    void nextLine() { while (p < e && *p != '\n') ++p; if (p < e) ++p; }
    bool num(quint64 &v)
    {
        sp();
        if (p >= e || *p < '0' || *p > '9')
            return false;
        v = 0;
        while (p < e && *p >= '0' && *p <= '9')
            v = v * 10 + quint64(*p++ - '0');
        return true;
    }
    bool snum(qint64 &v)
    {
        sp();
        bool neg = p < e && *p == '-';
        if (neg)
            ++p;
        quint64 u;
        if (!num(u))
            return false;
        v = neg ? -qint64(u) : qint64(u);
        return true;
    }
    QByteArray word()
    {
        sp();
        const char *s = p;
        while (p < e && *p != ' ' && *p != '\t' && *p != '\n')
            ++p;
        return QByteArray(s, int(p - s));
    }
    bool lit(const char *s)
    {
        size_t n = strlen(s);
        if (size_t(e - p) >= n && memcmp(p, s, n) == 0) {
            p += n;
            return true;
        }
        return false;
    }
    QByteArray rest()
    {
        sp();
        const char *s = p;
        while (p < e && *p != '\n')
            ++p;
        const char *t = p;
        while (t > s && (t[-1] == ' ' || t[-1] == '\t' || t[-1] == '\r'))
            --t;
        return QByteArray(s, int(t - s));
    }
};

bool readCpuTimes(Cur &c, CpuTimes &t)
{
    quint64 *f[] = {&t.user, &t.nice, &t.system, &t.idle, &t.iowait, &t.irq, &t.softirq, &t.steal, &t.guest, &t.guestNice};
    for (quint64 *x : f) {
        if (!c.num(*x))
            break;
    }
    return true;
}

} // namespace

bool parseStat(const QByteArray &data, StatInfo &out)
{
    out = StatInfo();
    Cur c(data);
    bool any = false;
    while (!c.end()) {
        if (c.lit("cpu")) {
            if (c.p < c.e && *c.p == ' ') {
                readCpuTimes(c, out.all);
                any = true;
            } else {
                quint64 id;
                if (c.num(id)) {
                    CpuTimes t;
                    readCpuTimes(c, t);
                    out.ids.append(int(id));
                    out.cpus.append(t);
                }
            }
        } else if (c.lit("ctxt ")) {
            c.num(out.ctxt);
        } else if (c.lit("intr ")) {
            c.num(out.intr);
        } else if (c.lit("softirq ")) {
            c.num(out.softirq);
        } else if (c.lit("processes ")) {
            c.num(out.forks);
        } else if (c.lit("procs_running ")) {
            quint64 v;
            if (c.num(v))
                out.running = int(v);
        } else if (c.lit("procs_blocked ")) {
            quint64 v;
            if (c.num(v))
                out.blocked = int(v);
        }
        c.nextLine();
    }
    return any;
}

QMap<QByteArray, quint64> parseMeminfo(const QByteArray &data)
{
    QMap<QByteArray, quint64> m;
    Cur c(data);
    while (!c.end()) {
        const char *s = c.p;
        while (c.p < c.e && *c.p != ':' && *c.p != '\n')
            ++c.p;
        if (c.p < c.e && *c.p == ':') {
            QByteArray key(s, int(c.p - s));
            ++c.p;
            quint64 v;
            if (c.num(v))
                m.insert(key, v);
        }
        c.nextLine();
    }
    return m;
}

bool parseDiskstats(const QByteArray &data, const QByteArray &dev, DiskStat &out)
{
    Cur c(data);
    while (!c.end()) {
        quint64 maj, min;
        if (c.num(maj) && c.num(min) && c.word() == dev) {
            quint64 v[20] = {};
            int n = 0;
            while (n < 20 && c.num(v[n]))
                ++n;
            if (n < 11)
                return false;
            out.reads = v[0];
            out.readsMerged = v[1];
            out.readSectors = v[2];
            out.readMs = v[3];
            out.writes = v[4];
            out.writesMerged = v[5];
            out.writeSectors = v[6];
            out.writeMs = v[7];
            out.inFlight = v[8];
            out.ioMs = v[9];
            out.weightedMs = v[10];
            // 11 basic, 4 discard and 2 flush numbers; older kernels have fewer
            if (n >= 17) {
                out.flushes = v[15];
                out.flushMs = v[16];
            }
            return true;
        }
        c.nextLine();
    }
    return false;
}

QByteArray findDisk(const QByteArray &data)
{
    QVector<QByteArray> names;
    Cur c(data);
    while (!c.end()) {
        quint64 a, b;
        if (c.num(a) && c.num(b))
            names.append(c.word());
        c.nextLine();
    }
    if (names.contains("vda"))
        return "vda";
    for (const QByteArray &n : names) {
        bool whole = false;
        if (n.startsWith("sd") && n.size() == 3)
            whole = true;
        else if (n.startsWith("vd") && n.size() == 3)
            whole = true;
        else if (n.startsWith("nvme") && n.contains('n') && !n.contains('p'))
            whole = true;
        else if (n.startsWith("mmcblk") && !n.contains('p'))
            whole = true;
        if (whole)
            return n;
    }
    return {};
}

bool parseNetDev(const QByteArray &data, const QByteArray &dev, NetStat &out)
{
    Cur c(data);
    while (!c.end()) {
        c.sp();
        const char *s = c.p;
        while (c.p < c.e && *c.p != ':' && *c.p != '\n')
            ++c.p;
        if (c.p < c.e && *c.p == ':' && QByteArray(s, int(c.p - s)) == dev) {
            ++c.p;
            quint64 v[16] = {};
            int n = 0;
            while (n < 16 && c.num(v[n]))
                ++n;
            if (n < 12)
                return false;
            out.rxBytes = v[0];
            out.rxPackets = v[1];
            out.rxErrs = v[2];
            out.rxDrop = v[3];
            out.txBytes = v[8];
            out.txPackets = v[9];
            out.txErrs = v[10];
            out.txDrop = v[11];
            return true;
        }
        c.nextLine();
    }
    return false;
}

QByteArray findNic(const QByteArray &data)
{
    QByteArray first;
    Cur c(data);
    while (!c.end()) {
        c.sp();
        const char *s = c.p;
        while (c.p < c.e && *c.p != ':' && *c.p != '\n')
            ++c.p;
        if (c.p < c.e && *c.p == ':') {
            QByteArray n(s, int(c.p - s));
            if (n == "eth0")
                return n;
            if (n != "lo" && first.isEmpty())
                first = n;
        }
        c.nextLine();
    }
    return first;
}

bool parseIrqTable(const QByteArray &data, IrqTable &out)
{
    out = IrqTable();
    Cur c(data);
    // header: CPU0 CPU1 ...
    while (!c.eol()) {
        QByteArray w = c.word();
        if (w.startsWith("CPU"))
            out.cpuIds.append(w.mid(3).toInt());
        else if (w.isEmpty())
            break;
    }
    if (out.cpuIds.isEmpty())
        return false;
    c.nextLine();
    const int n = out.cpuIds.size();
    while (!c.end()) {
        c.sp();
        const char *s = c.p;
        while (c.p < c.e && *c.p != ':' && *c.p != '\n')
            ++c.p;
        if (c.p >= c.e || *c.p != ':') {
            c.nextLine();
            continue;
        }
        IrqRow r;
        r.label = QString::fromLatin1(s, int(c.p - s));
        ++c.p;
        r.counts.resize(n);
        for (int i = 0; i < n; ++i) {
            quint64 v;
            if (!c.num(v))
                break;
            r.counts[i] = v;
        }
        r.desc = QString::fromLatin1(c.rest()).simplified();
        out.rows.append(r);
        c.nextLine();
    }
    return true;
}

QVector<SchedCpu> parseSchedstat(const QByteArray &data)
{
    QVector<SchedCpu> out;
    Cur c(data);
    while (!c.end()) {
        if (c.lit("cpu") && c.p < c.e && *c.p >= '0' && *c.p <= '9') {
            quint64 id = 0;
            c.num(id);
            quint64 v[9] = {};
            int n = 0;
            while (n < 9 && c.num(v[n]))
                ++n;
            if (n >= 9) {
                SchedCpu s;
                s.cpu = int(id);
                s.yields = v[0];
                s.schedCount = v[2];
                s.goidle = v[3];
                s.ttwu = v[4];
                s.runNs = v[6];
                s.waitNs = v[7];
                s.timeslices = v[8];
                out.append(s);
            }
        }
        c.nextLine();
    }
    return out;
}

static void psiLine(Cur &c, PsiLine &l)
{
    while (!c.eol()) {
        QByteArray w = c.word();
        if (w.isEmpty())
            break;
        int eq = w.indexOf('=');
        if (eq < 0)
            continue;
        QByteArray k = w.left(eq), v = w.mid(eq + 1);
        if (k == "avg10")
            l.avg10 = v.toDouble();
        else if (k == "avg60")
            l.avg60 = v.toDouble();
        else if (k == "avg300")
            l.avg300 = v.toDouble();
        else if (k == "total")
            l.totalUs = v.toULongLong();
    }
}

Psi parsePsi(const QByteArray &data)
{
    Psi p;
    Cur c(data);
    while (!c.end()) {
        if (c.lit("some ")) {
            psiLine(c, p.some);
            p.valid = true;
        } else if (c.lit("full ")) {
            psiLine(c, p.full);
            p.hasFull = true;
        }
        c.nextLine();
    }
    return p;
}

bool parseTaskStat(const char *data, int len, TaskStat &out)
{
    // pid (comm) state ...; comm may hold spaces and brackets, so use the last ')'
    const char *end = data + len;
    const char *lp = static_cast<const char *>(memchr(data, '(', size_t(len)));
    if (!lp)
        return false;
    const char *rp = nullptr;
    for (const char *q = end - 1; q > lp; --q) {
        if (*q == ')') {
            rp = q;
            break;
        }
    }
    if (!rp)
        return false;
    out.tid = atoi(data);
    out.comm = QByteArray(lp + 1, int(rp - lp - 1));
    Cur c(rp + 1, int(end - rp - 1));
    c.sp();
    if (c.end())
        return false;
    out.state = *c.p++;
    // fields from 4 (ppid): index 0 here
    quint64 f[40] = {};
    qint64 sf[40] = {};
    int n = 0;
    while (n < 40) {
        qint64 v;
        if (!c.snum(v))
            break;
        sf[n] = v;
        f[n] = quint64(v);
        ++n;
    }
    if (n < 21)
        return false;
    out.ppid = int(sf[0]);
    out.minflt = f[6];
    out.majflt = f[8];
    out.utime = f[10];
    out.stime = f[11];
    out.priority = sf[14];
    out.nice = sf[15];
    out.numThreads = sf[16];
    out.startTime = f[18];
    out.rssPages = f[20];
    if (n > 35)
        out.processor = int(sf[35]);
    if (n > 36)
        out.rtPriority = int(sf[36]);
    if (n > 37)
        out.policy = int(sf[37]);
    return true;
}

bool parseTaskStatus(const char *data, int len, TaskStatus &out)
{
    Cur c(data, len);
    bool any = false;
    while (!c.end()) {
        if (c.lit("Name:")) {
            out.name = c.rest();
            any = true;
        } else if (c.lit("Tgid:")) {
            quint64 v;
            if (c.num(v))
                out.tgid = int(v);
        } else if (c.lit("Uid:")) {
            quint64 v;
            if (c.num(v))
                out.uid = quint32(v);
        } else if (c.lit("voluntary_ctxt_switches:")) {
            c.num(out.vol);
        } else if (c.lit("nonvoluntary_ctxt_switches:")) {
            c.num(out.invol);
        } else if (c.lit("Cpus_allowed_list:")) {
            out.cpusAllowed = c.rest();
        } else if (c.lit("VmRSS:")) {
            c.num(out.vmRssKb);
        }
        c.nextLine();
    }
    return any;
}

bool parseLoadavg(const QByteArray &data, LoadAvg &out)
{
    Cur c(data);
    QByteArray a = c.word(), b = c.word(), d = c.word(), e = c.word();
    int sl = e.indexOf('/');
    if (a.isEmpty() || sl < 0)
        return false;
    out.a1 = a.toDouble();
    out.a5 = b.toDouble();
    out.a15 = d.toDouble();
    out.running = e.left(sl).toInt();
    out.total = e.mid(sl + 1).toInt();
    return true;
}

double parseUptime(const QByteArray &data, double *idle)
{
    Cur c(data);
    QByteArray a = c.word(), b = c.word();
    if (idle)
        *idle = b.toDouble();
    return a.toDouble();
}

bool parseFileNr(const QByteArray &data, FileNr &out)
{
    Cur c(data);
    quint64 a, u, m;
    if (!c.num(a) || !c.num(u) || !c.num(m))
        return false;
    out.allocated = a;
    out.max = m;
    return true;
}

QVector<int> parseCpuList(const QByteArray &data)
{
    QVector<int> out;
    for (const QByteArray &part : data.trimmed().split(',')) {
        if (part.isEmpty())
            continue;
        int d = part.indexOf('-');
        if (d < 0) {
            out.append(part.toInt());
        } else {
            int a = part.left(d).toInt(), b = part.mid(d + 1).toInt();
            for (int i = a; i <= b && i - a < 4096; ++i)
                out.append(i);
        }
    }
    return out;
}

qint64 parseInt(const QByteArray &data, qint64 dflt)
{
    bool ok = false;
    qint64 v = data.trimmed().toLongLong(&ok);
    return ok ? v : dflt;
}

qint64 parseHex(const QByteArray &data)
{
    QByteArray t = data.trimmed();
    if (t.startsWith("0x"))
        t = t.mid(2);
    bool ok = false;
    qint64 v = t.toLongLong(&ok, 16);
    return ok ? v : -1;
}

QString kindOfCapacity(int capacity, int maxCapacity)
{
    if (capacity <= 0)
        return QStringLiteral("?");
    return capacity >= maxCapacity ? QStringLiteral("big") : QStringLiteral("small");
}

} // namespace ins

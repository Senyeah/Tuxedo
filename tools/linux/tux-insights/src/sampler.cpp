// SPDX-License-Identifier: GPL-2.0-or-later
#include "sampler.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonDocument>
#include <QJsonObject>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QNetworkRequest>
#include <QUrl>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <sys/syscall.h>
#include <unistd.h>

namespace ins {

namespace {

const char *const kHostUrl = "http://10.0.2.4/.tux/insights";

double steadySeconds()
{
    using namespace std::chrono;
    return duration<double>(steady_clock::now().time_since_epoch()).count();
}

struct SchedAttr {
    quint32 size;
    quint32 policy;
    quint64 flags;
    qint32 nice;
    quint32 priority;
    quint64 runtime, deadline, period;
    quint32 utilMin, utilMax;
};

bool getUclamp(int tid, int &mn, int &mx)
{
#ifdef SYS_sched_getattr
    SchedAttr a;
    memset(&a, 0, sizeof a);
    // a kernel without CONFIG_UCLAMP_TASK (Debian's) answers 0 and 0
    if (syscall(SYS_sched_getattr, tid, &a, sizeof a, 0u) == 0 && a.size >= sizeof a && (a.utilMin || a.utilMax)) {
        mn = int(a.utilMin);
        mx = int(a.utilMax);
        return true;
    }
#else
    Q_UNUSED(tid)
    Q_UNUSED(mn)
    Q_UNUSED(mx)
#endif
    return false;
}

// Without detail the host leaves these out; a file replay does the same.
QByteArray stripDetail(const QByteArray &json, bool detail)
{
    QJsonDocument doc = QJsonDocument::fromJson(json);
    if (!doc.isObject())
        return json;
    QJsonObject o = doc.object();
    o.insert("detail", detail);
    if (!detail) {
        QJsonObject e = o.value("engine").toObject();
        for (const char *k : {"translate_ms", "translated_insns", "host_words", "tr_waits", "tr_wait_ms", "dev_waits", "dev_wait_ms",
                              "syncs", "sync_ms", "dispatch"})
            e.remove(QLatin1String(k));
        o.insert("engine", e);
    }
    return QJsonDocument(o).toJson(QJsonDocument::Compact);
}

} // namespace

Sampler::Sampler(const FsRoot &fs, const QString &hostSource) : m_fs(fs), m_hostSource(hostSource)
{
    m_clkTck = sysconf(_SC_CLK_TCK) > 0 ? sysconf(_SC_CLK_TCK) : 100;
    m_pageSize = sysconf(_SC_PAGESIZE) > 0 ? sysconf(_SC_PAGESIZE) : 4096;
}

Sampler::~Sampler() = default;

void Sampler::start()
{
    m_net = new QNetworkAccessManager(this);
    m_timer = new QTimer(this);
    m_timer->setTimerType(Qt::CoarseTimer);
    bool ok = false;
    int ms = qEnvironmentVariableIntValue("TUX_INSIGHTS_INTERVAL_MS", &ok);
    m_interval = ok && ms >= 20 ? ms : 1000;
    m_timer->setInterval(m_interval);
    connect(m_timer, &QTimer::timeout, this, &Sampler::tick);
    m_timer->start();
    tick();
}

void Sampler::setHidden(bool hidden)
{
    if (hidden == m_hidden || !m_timer)
        return;
    m_hidden = hidden;
    m_timer->setInterval(hidden ? m_interval * 5 : m_interval);
    if (!hidden)
        tick();
}

void Sampler::setWants(int wants)
{
    m_wants = wants;
}

void Sampler::setDetail(bool on)
{
    m_detail = on;
}

void Sampler::sampleNow()
{
    tick();
}

// The Raw tab viewer: on this thread, so a slow file cannot stall the window, and cut at 256 KB
void Sampler::readRaw(const QString &path)
{
    constexpr int cap = 256 * 1024;
    const QString clean = QDir::cleanPath(path);
    QString text;
    if (clean != "/proc" && clean != "/sys" && !clean.startsWith("/proc/") && !clean.startsWith("/sys/")) {
        text = QStringLiteral("Only /proc and /sys files can be shown.");
    } else {
        const QString rel = m_fs.resolve(clean);
        if (rel.isEmpty()) {
            text = QStringLiteral("No such file, or it leaves /proc and /sys: %1").arg(clean);
        } else {
            const QByteArray p = rel.toLocal8Bit();
            QByteArray data = m_fs.read(p.constData(), cap + 1);
            if (data.isEmpty()) {
                const QStringList l = m_fs.listDir(p.constData());
                text = l.isEmpty() ? QStringLiteral("(empty)") : l.join('\n');
            } else {
                const bool cut = data.size() > cap;
                data.truncate(cap);
                text = QString::fromUtf8(data);
                if (cut)
                    text += QStringLiteral("\n\nShowing the first 256 KB");
            }
        }
    }
    emit rawReady(path, text);
}

void Sampler::tick()
{
    emit snapshotReady(collect());
    fetchHost();
}

Snapshot Sampler::collect()
{
    Snapshot s;
    s.seq = ++m_seq;
    s.clkTck = m_clkTck;
    s.pageSize = m_pageSize;
    if (m_fs.replay() && m_seq > 1)
        s.reset = m_fs.advance();
    const int wants = m_wants;

    s.uptime = parseUptime(m_fs.read("/proc/uptime", 256));
    // A replay takes its clock from the files, so rates are right at any speed
    if (m_fs.replay()) {
        if (m_seq == 1)
            m_vt = s.uptime;
        else
            m_vt += s.reset ? 1.0 : std::max(0.001, s.uptime - m_lastUp);
        m_lastUp = s.uptime;
        s.t = m_vt;
    } else {
        s.t = steadySeconds();
    }

    parseStat(m_fs.read("/proc/stat", 1 << 16), s.stat);
    s.mem = parseMeminfo(m_fs.read("/proc/meminfo", 1 << 14));

    QByteArray ds = m_fs.read("/proc/diskstats", 1 << 16);
    if (m_disk.isEmpty())
        m_disk = findDisk(ds);
    if (!m_disk.isEmpty() && parseDiskstats(ds, m_disk, s.disk)) {
        s.hasDisk = true;
        s.diskName = QString::fromLatin1(m_disk);
    }
    QByteArray nd = m_fs.read("/proc/net/dev", 1 << 14);
    if (m_nic.isEmpty())
        m_nic = findNic(nd);
    if (!m_nic.isEmpty() && parseNetDev(nd, m_nic, s.net)) {
        s.hasNet = true;
        s.nicName = QString::fromLatin1(m_nic);
    }
    s.psiCpu = parsePsi(m_fs.read("/proc/pressure/cpu", 512));
    s.psiIo = parsePsi(m_fs.read("/proc/pressure/io", 512));
    s.psiMem = parsePsi(m_fs.read("/proc/pressure/memory", 512));
    parseLoadavg(m_fs.read("/proc/loadavg", 256), s.load);
    parseFileNr(m_fs.read("/proc/sys/fs/file-nr", 128), s.files);

    QVector<int> pids = m_fs.numericDirs("/proc");
    s.processes = pids.size();

    if (wants & WantKernel) {
        s.hasKernel = true;
        parseIrqTable(m_fs.read("/proc/interrupts", 1 << 20), s.irq);
        parseIrqTable(m_fs.read("/proc/softirqs", 1 << 14), s.softirq);
        s.sched = parseSchedstat(m_fs.read("/proc/schedstat", 1 << 16));
    }
    readSys(s);
    if (wants & WantThreads)
        scanThreads(s, s.t);
    if (wants & WantGpu)
        scanDri(s, pids);
    return s;
}

void Sampler::readSys(Snapshot &s)
{
    if (m_sysAge++ >= 10) {
        m_sysAge = 0;
        m_cpuSys.clear();
        auto text = [&](const char *p) { return QString::fromLatin1(m_fs.read(p, 4096).trimmed()); };
        m_online = text("/sys/devices/system/cpu/online");
        m_possible = text("/sys/devices/system/cpu/possible");
        m_present = text("/sys/devices/system/cpu/present");
        m_kernel = text("/proc/sys/kernel/osrelease");
        for (const QString &name : m_fs.listDir("/sys/devices/system/cpu")) {
            if (!name.startsWith("cpu") || name.size() < 4 || !name.at(3).isDigit())
                continue;
            bool ok = false;
            int id = name.mid(3).toInt(&ok);
            if (!ok)
                continue;
            char p[256];
            auto path = [&](const char *leaf) {
                snprintf(p, sizeof p, "/sys/devices/system/cpu/%s/%s", name.toLatin1().constData(), leaf);
                return p;
            };
            CpuSys c;
            c.id = id;
            QByteArray on = m_fs.read(path("online"), 16);
            c.online = on.isEmpty() ? true : on.trimmed() == "1";
            c.capacity = int(parseInt(m_fs.read(path("cpu_capacity"), 16), 0));
            c.core = int(parseInt(m_fs.read(path("topology/core_id"), 16)));
            c.cluster = int(parseInt(m_fs.read(path("topology/cluster_id"), 16)));
            c.package = int(parseInt(m_fs.read(path("topology/physical_package_id"), 16)));
            c.clusterCpus = QString::fromLatin1(m_fs.read(path("topology/cluster_cpus_list"), 64).trimmed());
            m_cpuSys.append(c);
        }
        std::sort(m_cpuSys.begin(), m_cpuSys.end(), [](const CpuSys &a, const CpuSys &b) { return a.id < b.id; });
        m_hvcodec = false;
        for (const QString &dev : m_fs.listDir("/sys/bus/pci/devices")) {
            char p[256];
            snprintf(p, sizeof p, "/sys/bus/pci/devices/%s/vendor", dev.toLatin1().constData());
            qint64 v = parseHex(m_fs.read(p, 32));
            snprintf(p, sizeof p, "/sys/bus/pci/devices/%s/device", dev.toLatin1().constData());
            qint64 d = parseHex(m_fs.read(p, 32));
            if (v == 0x1af4 && d == 0x107f)
                m_hvcodec = true;
        }
    }
    s.cpuSys = m_cpuSys;
    s.online = m_online;
    s.possible = m_possible;
    s.present = m_present;
    s.kernel = m_kernel;
    s.hvcodec = m_hvcodec;
}

void Sampler::scanThreads(Snapshot &s, double now)
{
    s.hasThreads = true;
    ++m_gen;
    const QVector<int> pids = m_fs.numericDirs("/proc");
    QHash<int, QByteArray> procNames;
    s.threads.reserve(m_cache.size() + 16);
    char buf[4096];
    char path[96];
    for (int pid : pids) {
        snprintf(path, sizeof path, "/proc/%d/task", pid);
        const QVector<int> tids = m_fs.numericDirs(path);
        for (int tid : tids) {
            snprintf(path, sizeof path, "/proc/%d/task/%d/stat", pid, tid);
            int n = m_fs.readFile(path, buf, sizeof buf);
            TaskStat ts;
            if (n <= 0 || !parseTaskStat(buf, n, ts))
                continue;
            ThreadRow r;
            r.tid = tid;
            r.pid = pid;
            r.ppid = ts.ppid;
            r.comm = ts.comm;
            r.state = ts.state;
            r.cpu = ts.processor;
            r.nice = int(ts.nice);
            r.prio = int(ts.priority);
            r.policy = ts.policy;
            r.rtPrio = ts.rtPriority;
            r.numThreads = int(ts.numThreads);
            r.ticks = ts.utime + ts.stime;
            r.rssKb = ts.rssPages * quint64(m_pageSize) / 1024;
            if (tid == pid)
                procNames.insert(pid, ts.comm);

            Cache &c = m_cache[tid];
            const bool fresh = c.gen == 0;
            if (!fresh && now > c.t)
                r.cpuPct = double(r.ticks - qMin(r.ticks, c.ticks)) / double(m_clkTck) / (now - c.t) * 100.0;
            // after a replay wraps, the counters went back: keep the last rate
            if (s.reset)
                r.cpuPct = c.pct;
            else
                c.pct = r.cpuPct;
            c.ticks = r.ticks;
            c.t = now;
            c.gen = m_gen;

            // Slow fields: one thread in three each sample, new threads at once
            if (fresh || (quint64(tid) + m_gen) % 3 == 0) {
                snprintf(path, sizeof path, "/proc/%d/task/%d/status", pid, tid);
                n = m_fs.readFile(path, buf, sizeof buf);
                TaskStatus st;
                if (n > 0 && parseTaskStatus(buf, n, st)) {
                    if (!fresh && !s.reset && now > c.tStatus) {
                        c.volRate = double(st.vol - qMin(st.vol, c.vol)) / (now - c.tStatus);
                        c.involRate = double(st.invol - qMin(st.invol, c.invol)) / (now - c.tStatus);
                    }
                    c.vol = st.vol;
                    c.invol = st.invol;
                    c.tStatus = now;
                    c.uid = st.uid;
                    c.affinity = st.cpusAllowed;
                }
                snprintf(path, sizeof path, "/proc/%d/task/%d/wchan", pid, tid);
                n = m_fs.readFile(path, buf, 120);
                c.wchan = n > 0 ? QByteArray(buf, n).trimmed() : QByteArray();
                if (c.wchan == "0")
                    c.wchan.clear();
                if (m_fs.replay()) {
                    snprintf(path, sizeof path, "/proc/%d/task/%d/uclamp", pid, tid);
                    n = m_fs.readFile(path, buf, 64);
                    if (n > 0) {
                        int a = 0, b = 0;
                        buf[n < 63 ? n : 63] = 0;
                        if (sscanf(buf, "%d %d", &a, &b) == 2) {
                            c.uclampMin = a;
                            c.uclampMax = b;
                        }
                    }
                } else {
                    getUclamp(tid, c.uclampMin, c.uclampMax);
                }
            }
            r.vol = c.vol;
            r.invol = c.invol;
            r.volRate = c.volRate;
            r.involRate = c.involRate;
            r.uid = c.uid;
            r.affinity = c.affinity;
            r.wchan = c.wchan;
            r.uclampMin = c.uclampMin;
            r.uclampMax = c.uclampMax;
            s.threads.append(r);
        }
    }
    for (auto it = m_cache.begin(); it != m_cache.end();) {
        if (it->gen != m_gen)
            it = m_cache.erase(it);
        else
            ++it;
    }
    for (ThreadRow &r : s.threads)
        r.procName = procNames.value(r.pid, r.comm);
}

void Sampler::scanDri(Snapshot &s, const QVector<int> &pids)
{
    s.hasGpu = true;
    char path[96];
    QHash<int, bool> seen;
    for (int pid : pids) {
        snprintf(path, sizeof path, "/proc/%d/fd", pid);
        const QVector<int> fds = m_fs.numericDirs(path);
        for (int fd : fds) {
            snprintf(path, sizeof path, "/proc/%d/fd/%d", pid, fd);
            QByteArray t = m_fs.readLink(path);
            if (!t.startsWith("/dev/dri/"))
                continue;
            DriProc d;
            d.pid = pid;
            d.node = QString::fromLatin1(t.mid(9));
            snprintf(path, sizeof path, "/proc/%d/comm", pid);
            d.name = QString::fromLocal8Bit(m_fs.read(path, 64).trimmed());
            if (d.node.startsWith("renderD")) {
                if (!m_vaCache.contains(pid)) {
                    snprintf(path, sizeof path, "/proc/%d/maps", pid);
                    m_vaCache.insert(pid, m_fs.read(path, 1 << 20).contains("libva"));
                }
                d.va = m_vaCache.value(pid);
            }
            seen.insert(pid, true);
            s.dri.append(d);
        }
    }
    for (auto it = m_vaCache.begin(); it != m_vaCache.end();) {
        if (!pids.contains(it.key()))
            it = m_vaCache.erase(it);
        else
            ++it;
    }
}

void Sampler::fetchHost()
{
    if (m_hostBusy)
        return;
    if (m_hostFails >= 3 && m_hostSkip++ < 9)
        return;
    m_hostSkip = 0;
    const bool detail = m_detail;

    const bool isUrl = m_hostSource.isEmpty() || m_hostSource.startsWith("http://") || m_hostSource.startsWith("https://");
    if (!isUrl) {
        QByteArray body;
        QFileInfo fi(m_hostSource);
        if (fi.isDir()) {
            QStringList files = QDir(m_hostSource).entryList({"*.json"}, QDir::Files);
            std::sort(files.begin(), files.end(), [](const QString &a, const QString &b) { return a.toInt() < b.toInt(); });
            if (!files.isEmpty()) {
                QFile f(QDir(m_hostSource).filePath(files.at(m_hostIndex % files.size())));
                m_hostReset = m_hostIndex > 0 && m_hostIndex % files.size() == 0;
                ++m_hostIndex;
                if (f.open(QIODevice::ReadOnly))
                    body = f.readAll();
            }
        } else {
            QFile f(m_hostSource);
            if (f.open(QIODevice::ReadOnly))
                body = f.readAll();
        }
        hostDone(body.isEmpty() ? body : stripDetail(body, detail), !body.isEmpty());
        return;
    }

    QUrl url(m_hostSource.isEmpty() ? QString::fromLatin1(kHostUrl) : m_hostSource);
    if (detail)
        url.setQuery(QStringLiteral("detail=1"));
    QNetworkRequest req(url);
    req.setTransferTimeout(1500);
    req.setAttribute(QNetworkRequest::CacheLoadControlAttribute, QNetworkRequest::AlwaysNetwork);
    m_hostBusy = true;
    QNetworkReply *reply = m_net->get(req);
    connect(reply, &QNetworkReply::finished, this, [this, reply] {
        const bool ok = reply->error() == QNetworkReply::NoError;
        QByteArray body = ok ? reply->readAll() : QByteArray();
        reply->deleteLater();
        m_hostBusy = false;
        hostDone(body, ok);
    });
}

void Sampler::hostDone(const QByteArray &body, bool ok)
{
    HostData h;
    if (ok)
        h = parseHost(body);
    if (h.valid)
        m_hostFails = 0;
    else
        ++m_hostFails;
    h.wallMs = steadySeconds() * 1000.0;
    h.reset = m_hostReset;
    m_hostReset = false;
    emit hostReady(h);
}

} // namespace ins

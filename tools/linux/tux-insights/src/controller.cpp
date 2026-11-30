// SPDX-License-Identifier: GPL-2.0-or-later
#include "controller.h"

#include "fmt.h"

#include <QMetaObject>
#include <QQmlEngine>
#include <QSet>
#include <algorithm>
#include <cmath>

namespace ins {

namespace {

quint64 d(quint64 a, quint64 b)
{
    return a >= b ? a - b : 0;
}

double dd(double a, double b)
{
    return a >= b ? a - b : 0;
}

QString stateTint(const QString &s)
{
    if (s == "guest")
        return "ok";
    if (s == "translate" || s == "helper")
        return "info";
    if (s == "sync" || s == "flush" || s == "parked")
        return "warn";
    if (s == "idle")
        return "idle";
    if (s == "off")
        return "off";
    if (s == "halted")
        return "bad";
    return {};
}

Cell mk(const QString &text, double sort, bool right = true, const QString &tint = {}, const QString &tip = {}, double heat = 0,
        bool chip = false)
{
    Cell c;
    c.text = text;
    c.sort = sort;
    c.right = right;
    c.tint = tint;
    c.tip = tip;
    c.heat = heat;
    c.chip = chip;
    return c;
}

QString p1(double v)
{
    return QString::number(v, 'f', 1);
}

QString rateText(double v)
{
    if (v <= 0)
        return QStringLiteral("-");
    return QString::number(v, 'f', v < 10 ? 1 : 0);
}

} // namespace

Controller::Controller(const FsRoot &fs, const QString &hostSource, QObject *parent)
    : QObject(parent), m_fs(fs), m_map(this)
{
    qRegisterMetaType<Snapshot>("ins::Snapshot");
    qRegisterMetaType<HostData>("ins::HostData");
    m_cores.configure({"CPU", "Kind", "Capacity", "Online", "User %", "Sys %", "IRQ %", "Soft %", "IOwait %", "Idle %", "Host %",
                       "QoS", "State", "EL", "WFI/s", "WFI %"},
                      0, true);
    m_cores.setHeaderTips({"Guest CPU number", "Big or small, from the device tree", "Capacity the guest scheduler uses",
                           "Powered on in the guest", "Guest user time, in percent", "Guest system time, in percent",
                           "Guest hard interrupt time, in percent", "Guest softirq time, in percent",
                           "Guest I/O wait time, in percent", "Guest idle time, in percent",
                           "CPU time of the host thread that runs this CPU, in percent of one host core",
                           "Class of that host thread, the only hint the host gives about the core type",
                           "What the engine does with this CPU now", "Exception level of the guest code now",
                           "WFI sleeps per second", "Time in WFI sleeps, in percent"});
    m_hostThreads.configure({"Name", "TID", "Class", "State", "Priority", "CPU %", "CPU time"}, 5, false);

    m_sampler = new Sampler(fs, hostSource);
    m_sampler->moveToThread(&m_thread);
    connect(&m_thread, &QThread::finished, m_sampler, &QObject::deleteLater);
    connect(m_sampler, &Sampler::snapshotReady, this, &Controller::ingest, Qt::QueuedConnection);
    connect(m_sampler, &Sampler::hostReady, this, &Controller::ingestHost, Qt::QueuedConnection);
    m_thread.start();
    QMetaObject::invokeMethod(m_sampler, "start", Qt::QueuedConnection);
    set("host.ok", false);
}

Controller::~Controller()
{
    m_thread.quit();
    m_thread.wait();
}

void Controller::setDetail(bool on)
{
    if (on == m_detail)
        return;
    m_detail = on;
    m_sampler->setDetail(on);
    emit detailChanged();
}

void Controller::setView(int tab, const QString &page)
{
    int w = 0;
    if (tab == 0 && (page == "processes" || page == "details"))
        w |= WantThreads;
    if (tab == 0 && (page == "gpu" || page == "vdec" || page == "venc"))
        w |= WantGpu;
    if (tab == 3)
        w |= WantKernel;
    m_sampler->setWants(w);
}

void Controller::setHidden(bool hidden)
{
    QMetaObject::invokeMethod(m_sampler, "setHidden", Qt::QueuedConnection, Q_ARG(bool, hidden));
}

QObject *Controller::series(const QString &name)
{
    SeriesBuf *&s = m_series[name];
    if (!s) {
        s = new SeriesBuf(this);
        QQmlEngine::setObjectOwnership(s, QQmlEngine::CppOwnership);
    }
    return s;
}

void Controller::push(const QString &name, double t, double v)
{
    static_cast<SeriesBuf *>(series(name))->push(t, v);
}

void Controller::set(const QString &key, const QVariant &v)
{
    QString k = key;
    k.replace('.', '_');
    if (m_map.value(k) != v || !m_map.contains(k))
        m_map.insert(k, v);
}

QString Controller::thermalText(int v) const
{
    switch (v) {
    case 0: return QStringLiteral("Nominal");
    case 1: return QStringLiteral("Fair");
    case 2: return QStringLiteral("Serious");
    case 3: return QStringLiteral("Critical");
    default: return QStringLiteral("Unknown");
    }
}

QStringList Controller::rawFiles() const
{
    return {"/proc/stat",          "/proc/meminfo",       "/proc/interrupts",  "/proc/softirqs",     "/proc/schedstat",
            "/proc/diskstats",     "/proc/net/dev",       "/proc/loadavg",     "/proc/uptime",       "/proc/cpuinfo",
            "/proc/vmstat",        "/proc/pressure/cpu",  "/proc/pressure/io", "/proc/pressure/memory", "/proc/version",
            "/proc/cmdline",       "/proc/iomem",         "/proc/devices",     "/proc/buddyinfo",    "/proc/zoneinfo",
            "/proc/sys/fs/file-nr", "/sys/devices/system/cpu/online", "/sys/devices/system/cpu/cpu0/cpu_capacity",
            "/sys/devices/system/cpu", "/sys/bus/pci/devices"};
}

QString Controller::readFile(const QString &path) const
{
    if (!path.startsWith("/proc") && !path.startsWith("/sys"))
        return QStringLiteral("Only /proc and /sys files can be shown.");
    const QByteArray p = path.toLocal8Bit();
    QByteArray data = m_fs.read(p.constData(), 1 << 20);
    if (data.isEmpty()) {
        QStringList l = m_fs.listDir(p.constData());
        if (!l.isEmpty())
            return l.join('\n');
        if (!m_fs.exists(p.constData()))
            return QStringLiteral("No such file: %1").arg(path);
        return QStringLiteral("(empty)");
    }
    return QString::fromUtf8(data);
}

// ---- guest samples

void Controller::ingest(const Snapshot &s)
{
    m_last = s;
    m_haveLast = true;

    set("sys.kernel", s.kernel);
    set("sys.online", s.online);
    set("sys.possible", s.possible);
    set("sys.present", s.present);
    set("sys.pagesize", double(s.pageSize));

    // Memory
    auto kb = [&](const char *k) { return double(s.mem.value(k)); };
    const double total = kb("MemTotal"), free = kb("MemFree"), avail = kb("MemAvailable"), buffers = kb("Buffers");
    const double cache = kb("Cached") + kb("SReclaimable");
    const double used = std::max(0.0, total - free - buffers - cache);
    set("mem.total", total);
    set("mem.free", free);
    set("mem.avail", avail);
    set("mem.buffers", buffers);
    set("mem.cache", cache);
    set("mem.used", used);
    set("mem.usedPct", total > 0 ? used / total * 100.0 : 0.0);
    set("mem.swapTotal", kb("SwapTotal"));
    set("mem.swapUsed", kb("SwapTotal") - kb("SwapFree"));
    set("mem.dirty", kb("Dirty"));
    set("mem.writeback", kb("Writeback"));
    set("mem.slab", kb("Slab"));
    set("mem.pagetables", kb("PageTables"));
    set("mem.shmem", kb("Shmem"));
    set("mem.anon", kb("AnonPages"));
    set("mem.mapped", kb("Mapped"));
    set("mem.commit", kb("Committed_AS"));
    set("mem.commitLimit", kb("CommitLimit"));
    push("mem", s.t, total > 0 ? used / total * 100.0 : 0.0);

    struct Pr {
        const char *name;
        const Psi *p;
    } prs[] = {{"cpu", &s.psiCpu}, {"io", &s.psiIo}, {"mem", &s.psiMem}};
    for (const Pr &pr : prs) {
        const QString b = QStringLiteral("psi.") + pr.name;
        set(b + ".ok", pr.p->valid);
        set(b + ".some10", pr.p->some.avg10);
        set(b + ".some60", pr.p->some.avg60);
        set(b + ".some300", pr.p->some.avg300);
        set(b + ".someTotal", double(pr.p->some.totalUs));
        set(b + ".hasFull", pr.p->hasFull);
        set(b + ".full10", pr.p->full.avg10);
        set(b + ".full60", pr.p->full.avg60);
        set(b + ".full300", pr.p->full.avg300);
        set(b + ".fullTotal", double(pr.p->full.totalUs));
    }

    set("cpu.procs", double(s.processes));
    set("cpu.threads", double(s.load.total));
    set("cpu.fds", double(s.files.allocated));
    set("cpu.fdMax", double(s.files.max));
    set("cpu.uptime", s.uptime);
    set("cpu.running", double(s.stat.running));
    set("cpu.blocked", double(s.stat.blocked));
    set("cpu.load1", s.load.a1);
    set("cpu.load5", s.load.a5);
    set("cpu.load15", s.load.a15);
    set("cpu.ctxtTotal", double(s.stat.ctxt));
    set("cpu.intrTotal", double(s.stat.intr));
    set("disk.name", s.diskName);
    set("disk.present", s.hasDisk);
    set("net.name", s.nicName);
    set("net.present", s.hasNet);
    set("video.hvcodec", s.hvcodec);

    if (m_havePrev && !s.reset) {
        const double dt = s.t - m_prev.t;
        if (dt > 0.001) {
            guestRates(s, m_prev, dt);
            buildCoreTable();
            buildKernelTables(s, m_prev, dt);
        }
    } else {
        buildCoreTable();
    }

    if (s.hasThreads) {
        m_threads.setThreads(s.threads);
        m_procs.setThreads(s.threads);
    }
    if (s.hasGpu) {
        m_gpuProcs.clear();
        m_videoProcs.clear();
        QSet<QString> seenG, seenV;
        for (const DriProc &p : s.dri) {
            QString k = QString::number(p.pid) + p.node;
            if (!seenG.contains(k)) {
                seenG.insert(k);
                m_gpuProcs.append(QVariantMap{{"pid", p.pid}, {"name", p.name}, {"node", p.node}});
            }
            if (p.va && !seenV.contains(QString::number(p.pid))) {
                seenV.insert(QString::number(p.pid));
                m_videoProcs.append(QVariantMap{{"pid", p.pid}, {"name", p.name}, {"node", p.node}});
            }
        }
        emit procsChanged();
    }
    m_prev = s;
    m_havePrev = true;
}

void Controller::guestRates(const Snapshot &s, const Snapshot &p, double dt)
{
    // CPU
    const CpuTimes &a = s.stat.all, &b = p.stat.all;
    const double tot = double(d(a.total(), b.total()));
    auto pct = [&](quint64 x, quint64 y, double t) { return t > 0 ? 100.0 * double(d(x, y)) / t : 0.0; };
    const double util = tot > 0 ? 100.0 * (tot - double(d(a.idle, b.idle)) - double(d(a.iowait, b.iowait))) / tot : 0.0;
    set("cpu.util", util);
    set("cpu.steal", pct(a.steal, b.steal, tot));
    set("cpu.ctxt", double(d(s.stat.ctxt, p.stat.ctxt)) / dt);
    set("cpu.intr", double(d(s.stat.intr, p.stat.intr)) / dt);
    set("cpu.softirqs", double(d(s.stat.softirq, p.stat.softirq)) / dt);
    set("cpu.forks", double(d(s.stat.forks, p.stat.forks)) / dt);
    push("cpu", s.t, util);

    QHash<int, CpuTimes> prevCpu;
    for (int i = 0; i < p.stat.ids.size(); ++i)
        prevCpu.insert(p.stat.ids[i], p.stat.cpus[i]);
    m_cpuPct.clear();
    for (int i = 0; i < s.stat.ids.size(); ++i) {
        const int id = s.stat.ids[i];
        if (!prevCpu.contains(id))
            continue;
        const CpuTimes &x = s.stat.cpus[i], &y = prevCpu[id];
        const double t = double(d(x.total(), y.total()));
        CpuPct c;
        c.present = true;
        c.user = pct(x.user + x.nice, y.user + y.nice, t);
        c.sys = pct(x.system, y.system, t);
        c.irq = pct(x.irq, y.irq, t);
        c.soft = pct(x.softirq, y.softirq, t);
        c.iow = pct(x.iowait, y.iowait, t);
        c.idle = pct(x.idle, y.idle, t);
        c.util = t > 0 ? 100.0 - c.idle - c.iow : 0;
        m_cpuPct.insert(id, c);
        push(QStringLiteral("cpu.%1").arg(id), s.t, c.util);
    }

    // Disk
    if (s.hasDisk && p.hasDisk) {
        const DiskStat &x = s.disk, &y = p.disk;
        const double active = std::min(100.0, double(d(x.ioMs, y.ioMs)) / (dt * 10.0));
        const double rd = double(d(x.readSectors, y.readSectors)) * 512.0 / dt;
        const double wr = double(d(x.writeSectors, y.writeSectors)) * 512.0 / dt;
        const double ops = double(d(x.reads, y.reads) + d(x.writes, y.writes));
        const double resp = ops > 0 ? double(d(x.readMs, y.readMs) + d(x.writeMs, y.writeMs)) / ops : 0.0;
        set("disk.active", active);
        set("disk.readBps", rd);
        set("disk.writeBps", wr);
        set("disk.resp", resp);
        set("disk.queue", double(d(x.weightedMs, y.weightedMs)) / (dt * 1000.0));
        set("disk.inflight", double(x.inFlight));
        set("disk.iopsRead", double(d(x.reads, y.reads)) / dt);
        set("disk.iopsWrite", double(d(x.writes, y.writes)) / dt);
        set("disk.readTotal", double(x.readSectors) * 512.0);
        set("disk.writeTotal", double(x.writeSectors) * 512.0);
        push("disk.active", s.t, active);
        push("disk.read", s.t, rd);
        push("disk.write", s.t, wr);
    }

    // Network
    if (s.hasNet && p.hasNet) {
        const double tx = double(d(s.net.txBytes, p.net.txBytes)) / dt, rx = double(d(s.net.rxBytes, p.net.rxBytes)) / dt;
        set("net.txBps", tx);
        set("net.rxBps", rx);
        set("net.txPps", double(d(s.net.txPackets, p.net.txPackets)) / dt);
        set("net.rxPps", double(d(s.net.rxPackets, p.net.rxPackets)) / dt);
        set("net.txTotal", double(s.net.txBytes));
        set("net.rxTotal", double(s.net.rxBytes));
        set("net.errs", double(s.net.txErrs + s.net.rxErrs));
        set("net.drops", double(s.net.txDrop + s.net.rxDrop));
        push("net.tx", s.t, tx);
        push("net.rx", s.t, rx);
    }
}

void Controller::buildCoreTable()
{
    if (!m_haveLast)
        return;
    const Snapshot &s = m_last;
    QMap<int, const CpuSys *> sys;
    for (const CpuSys &c : s.cpuSys)
        sys.insert(c.id, &c);
    QMap<int, const HostVcpu *> hv;
    for (const HostVcpu &v : m_host.vcpus)
        hv.insert(v.i, &v);
    QSet<int> ids;
    for (int id : s.stat.ids)
        ids.insert(id);
    for (int id : sys.keys())
        ids.insert(id);
    for (int id : hv.keys())
        ids.insert(id);
    QVector<int> order(ids.begin(), ids.end());
    std::sort(order.begin(), order.end());

    int maxCap = 0;
    for (int id : order) {
        int cap = sys.contains(id) && sys[id]->capacity > 0 ? sys[id]->capacity : (hv.contains(id) ? hv[id]->capacity : 0);
        maxCap = std::max(maxCap, cap);
    }
    int big = 0, small = 0, capBig = 0, capSmall = 0;
    QVector<QVector<Cell>> rows;
    QVariantList cpuList;
    const bool hostOk = m_host.valid;
    const QString na = QStringLiteral("Not available");
    for (int id : order) {
        const int cap = sys.contains(id) && sys[id]->capacity > 0 ? sys[id]->capacity : (hv.contains(id) ? hv[id]->capacity : 0);
        QString kind = hv.contains(id) && !hv[id]->kind.isEmpty() ? hv[id]->kind : kindOfCapacity(cap, maxCap);
        const bool inStat = m_cpuPct.contains(id) || s.stat.ids.contains(id);
        bool online = sys.contains(id) ? sys[id]->online : inStat;
        QString state = hv.contains(id) ? hv[id]->state : QString();
        if (!state.isEmpty() && state == "off")
            online = false;
        (kind == "big" ? big : small)++;
        (kind == "big" ? capBig : capSmall) = cap;
        const CpuPct c = m_cpuPct.value(id);
        const bool have = c.present;
        auto pc = [&](double v, bool heat = true) {
            return have ? mk(p1(v), v, true, {}, {}, heat ? std::min(1.0, v / 100.0) : 0.0) : mk("-", -1);
        };
        VcpuRate vr = m_vcpuRate.value(id);
        QVector<Cell> r;
        r << mk(QString::number(id), id, false) << mk(kind, kind == "big" ? 1 : 0, false)
          << mk(cap > 0 ? QString::number(cap) : "-", cap) << mk(online ? "Yes" : "No", online ? 1 : 0, false, online ? "" : "dim");
        r << pc(c.user) << pc(c.sys) << pc(c.irq) << pc(c.soft) << pc(c.iow) << pc(c.idle, false);
        if (hv.contains(id) && hostOk) {
            const HostVcpu &v = *hv[id];
            r << mk(p1(vr.hostPct), vr.hostPct, true, {}, QStringLiteral("%1 ms of host thread CPU time").arg(qint64(v.hostMs)),
                    std::min(1.0, vr.hostPct / 100.0))
              << mk(v.qos, 0, false)
              << mk(v.state, 0, false, stateTint(v.state), QStringLiteral("Engine state now"), 0, true)
              << mk(v.el == 0 ? "EL0" : v.el == 1 ? "EL1" : "-", v.el, false)
              << mk(rateText(vr.wfiPerSec), vr.wfiPerSec, true, {}, QStringLiteral("%1 WFI sleeps in total").arg(qint64(v.wfi)))
              << mk(p1(vr.wfiIdlePct), vr.wfiIdlePct, true, {}, QStringLiteral("%1 ms in WFI in total").arg(qint64(v.wfiMs)));
        } else {
            for (int i = 0; i < 6; ++i)
                r << mk("-", -1, i >= 4, "dim", na);
        }
        rows.append(r);

        QVariantMap cm{{"id", id},
                       {"label", QStringLiteral("CPU %1").arg(id)},
                       {"kind", kind},
                       {"capacity", cap},
                       {"online", online},
                       {"util", have ? c.util : 0.0},
                       {"state", hostOk ? state : QString()},
                       {"tint", hostOk ? stateTint(state) : QString()}};
        cpuList.append(cm);
    }
    set("cpu.count", double(order.size()));
    set("cpu.big", double(big));
    set("cpu.small", double(small));
    set("cpu.capBig", double(capBig));
    set("cpu.capSmall", double(capSmall));
    m_cores.setRows(std::move(rows));
    m_cpuList = cpuList;
    emit cpusChanged();
}

void Controller::buildKernelTables(const Snapshot &s, const Snapshot &p, double dt)
{
    if (!s.hasKernel)
        return;
    auto tableOf = [&](GridModel &m, const IrqTable &cur, const IrqTable &prev, bool withDesc) {
        QStringList h;
        h << (withDesc ? "IRQ" : "Softirq");
        if (withDesc)
            h << "Source";
        h << "Total/s";
        for (int id : cur.cpuIds)
            h << QStringLiteral("CPU%1").arg(id);
        const int sortCol = withDesc ? 2 : 1;
        m.configure(h, sortCol, false);
        QHash<QString, const IrqRow *> prevRows;
        if (p.hasKernel)
            for (const IrqRow &r : prev.rows)
                prevRows.insert(r.label, &r);
        QVector<QVector<Cell>> rows;
        for (const IrqRow &r : cur.rows) {
            const IrqRow *pr = prevRows.value(r.label, nullptr);
            QVector<Cell> row;
            row << mk(r.label, 0, false);
            if (withDesc)
                row << mk(r.desc, 0, false);
            QVector<double> rate(r.counts.size(), 0.0);
            double sum = 0;
            quint64 rawSum = 0;
            for (int i = 0; i < r.counts.size(); ++i) {
                if (pr && pr->counts.size() == r.counts.size())
                    rate[i] = double(d(r.counts[i], pr->counts[i])) / dt;
                sum += rate[i];
                rawSum += r.counts[i];
            }
            row << mk(rateText(sum), sum, true, {}, QStringLiteral("%1 in total").arg(rawSum), std::min(1.0, sum / 2000.0));
            for (int i = 0; i < r.counts.size(); ++i)
                row << mk(rateText(rate[i]), rate[i], true, rate[i] > 0 ? QString() : "dim",
                          QStringLiteral("%1 on CPU%2 in total").arg(r.counts[i]).arg(cur.cpuIds.value(i)), std::min(1.0, rate[i] / 1000.0));
            rows.append(row);
        }
        m.setRows(std::move(rows));
    };
    tableOf(m_irq, s.irq, p.irq, true);
    tableOf(m_softirq, s.softirq, p.softirq, false);

    // Scheduler statistics per CPU
    m_sched.configure({"CPU", "Run time %", "Wait time %", "Timeslices/s", "Schedules/s", "Idle entries/s", "Wakeups/s",
                       "Wait per slice"},
                      0, true);
    QHash<int, SchedCpu> ps;
    for (const SchedCpu &c : p.sched)
        ps.insert(c.cpu, c);
    QVector<QVector<Cell>> rows;
    for (const SchedCpu &c : s.sched) {
        if (!ps.contains(c.cpu))
            continue;
        const SchedCpu &o = ps[c.cpu];
        const double run = double(d(c.runNs, o.runNs)) / (dt * 1e7), wait = double(d(c.waitNs, o.waitNs)) / (dt * 1e7);
        const double slices = double(d(c.timeslices, o.timeslices));
        const double perSlice = slices > 0 ? double(d(c.waitNs, o.waitNs)) / slices / 1e6 : 0.0;
        QVector<Cell> r;
        r << mk(QString::number(c.cpu), c.cpu, false)
          << mk(p1(run), run, true, {}, QStringLiteral("%1 ns run time in total").arg(c.runNs), std::min(1.0, run / 100.0))
          << mk(p1(wait), wait, true, {}, QStringLiteral("%1 ns wait time in total").arg(c.waitNs), std::min(1.0, wait / 100.0))
          << mk(rateText(slices / dt), slices / dt, true, {}, QStringLiteral("%1 in total").arg(c.timeslices))
          << mk(rateText(double(d(c.schedCount, o.schedCount)) / dt), double(d(c.schedCount, o.schedCount)) / dt, true, {},
                QStringLiteral("%1 in total").arg(c.schedCount))
          << mk(rateText(double(d(c.goidle, o.goidle)) / dt), double(d(c.goidle, o.goidle)) / dt, true, {},
                QStringLiteral("%1 in total").arg(c.goidle))
          << mk(rateText(double(d(c.ttwu, o.ttwu)) / dt), double(d(c.ttwu, o.ttwu)) / dt, true, {},
                QStringLiteral("%1 in total").arg(c.ttwu))
          << mk(Fmt::ms(perSlice), perSlice);
        rows.append(r);
    }
    m_sched.setRows(std::move(rows));

    m_topo.configure({"CPU", "Online", "Capacity", "Core", "Cluster", "Package", "Cluster CPUs"}, 0, true);
    QVector<QVector<Cell>> trows;
    for (const CpuSys &c : s.cpuSys) {
        auto num = [](int v) { return v >= 0 ? QString::number(v) : QStringLiteral("-"); };
        QVector<Cell> r;
        r << mk(QString::number(c.id), c.id, false) << mk(c.online ? "Yes" : "No", c.online, false, c.online ? "" : "dim")
          << mk(c.capacity > 0 ? QString::number(c.capacity) : "-", c.capacity) << mk(num(c.core), c.core)
          << mk(num(c.cluster), c.cluster) << mk(num(c.package), c.package)
          << mk(c.clusterCpus.isEmpty() ? "-" : c.clusterCpus, 0, false);
        trows.append(r);
    }
    m_topo.setRows(std::move(trows));
}

// ---- host samples

void Controller::ingestHost(const HostData &h)
{
    const bool was = m_host.valid;
    if (!h.valid) {
        m_host = HostData();
        m_hostPrev = HostData();
        m_vcpuRate.clear();
        set("host.ok", false);
        m_hostThreads.setRows({});
        buildCoreTable();
        if (was)
            emit hostChanged();
        return;
    }
    m_hostPrev = h.reset ? HostData() : m_host;
    m_host = h;
    set("host.detail", h.num("detail") > 0);

    for (auto it = h.n.constBegin(); it != h.n.constEnd(); ++it)
        set("h." + it.key(), it.value());
    for (auto it = h.s.constBegin(); it != h.s.constEnd(); ++it)
        set("h." + it.key(), it.value());
    set("host.thermalText", thermalText(int(h.num("host.thermal", -1))));
    const int lpm = int(h.num("host.low_power", -1));
    set("host.lowPowerText", lpm < 0 ? "Unknown" : lpm ? "On" : "Off");
    set("host.pcores", h.num("host.pcores", -1));
    set("host.ecores", h.num("host.ecores", -1));

    const HostData &p = m_hostPrev;
    if (!p.valid)
        m_hostT = m_hostT > 0 ? m_hostT + 1.0 : h.num("uptime_ms") / 1000.0;
    if (p.valid) {
        double dtH = (h.num("uptime_ms") - p.num("uptime_ms")) / 1000.0;
        if (dtH <= 0.0005)
            dtH = (h.wallMs - p.wallMs) / 1000.0;
        if (dtH > 0.0005)
            m_hostT += dtH;
        if (dtH > 0.0005) {
            for (auto it = h.n.constBegin(); it != h.n.constEnd(); ++it)
                if (p.n.contains(it.key()))
                    set("r." + it.key(), dd(it.value(), p.n.value(it.key())) / dtH);
            auto rate = [&](const char *k) { return dd(h.num(k), p.num(k)) / dtH; };
            const double t = m_hostT;

            const double dCpu = dd(h.num("host.cpu_ms"), p.num("host.cpu_ms"));
            const double dP = dd(h.num("host.pcore_ms"), p.num("host.pcore_ms"));
            // 0 pcore_ms means the host does not say
            const bool pKnown = h.num("host.pcore_ms") > 0;
            const double share = dCpu > 0 && pKnown ? std::min(100.0, dP / dCpu * 100.0) : 0.0;
            set("host.pshare", pKnown ? share : -1.0);
            set("host.cpuCores", dCpu / (dtH * 1000.0));
            set("host.stallRate", rate("host.stalls"));
            if (pKnown)
                push("host.pshare", t, share);
            push("host.cpu", t, dCpu / (dtH * 1000.0));
            push("host.stalls", t, rate("host.stalls"));

            const double gb = std::min(100.0, rate("gpu.busy_ms") / 10.0);
            set("gpu.busyPct", gb);
            push("gpu.busy", t, gb);
            push("gpu.frames", t, rate("gpu.frames"));
            const double db = std::min(100.0, rate("video.dec_ms") / 10.0), eb = std::min(100.0, rate("video.enc_ms") / 10.0);
            set("vdec.busyPct", db);
            set("venc.busyPct", eb);
            set("vdec.bitrate", rate("video.dec_bytes") * 8.0);
            set("venc.bitrate", rate("video.enc_bytes") * 8.0);
            push("vdec.busy", t, db);
            push("venc.busy", t, eb);
            push("engine.blocks", t, rate("engine.blocks_run"));
            push("engine.translations", t, rate("engine.translations"));
            push("engine.exceptions", t, rate("engine.exceptions"));
            push("engine.interrupts", t, rate("engine.interrupts"));
            set("engine.translatePct", std::min(100.0, rate("engine.translate_ms") / 10.0));
            set("disk.hostReadMs", rate("disk.read_ms"));
            set("disk.hostWriteMs", rate("disk.write_ms"));

            // Host threads
            QHash<qint64, double> prevMs;
            for (const HostThread &x : p.threads)
                prevMs.insert(x.tid, x.cpuMs);
            QVector<QVector<Cell>> rows;
            for (const HostThread &x : h.threads) {
                const double pct = prevMs.contains(x.tid) ? dd(x.cpuMs, prevMs[x.tid]) / (dtH * 10.0) : 0.0;
                QString tint = x.state == "running" ? "ok" : x.state == "uninterruptible" ? "warn" : x.state == "halted" ? "bad" : "dim";
                rows.append({mk(x.name, 0, false), mk(QString::number(x.tid), double(x.tid)), mk(x.qos, 0, false),
                             mk(x.state, 0, false, tint), mk(QString::number(x.pri), x.pri), mk(p1(pct), pct, true, {}, {}, std::min(1.0, pct / 100.0)),
                             mk(Fmt::ms(x.cpuMs), x.cpuMs, true, {}, QStringLiteral("%1 ms").arg(qint64(x.cpuMs)))});
            }
            m_hostThreads.setRows(std::move(rows));

            // Guest CPUs
            QHash<int, const HostVcpu *> pv;
            for (const HostVcpu &v : p.vcpus)
                pv.insert(v.i, &v);
            m_vcpuRate.clear();
            for (const HostVcpu &v : h.vcpus) {
                if (!pv.contains(v.i))
                    continue;
                VcpuRate r;
                r.hostPct = dd(v.hostMs, pv[v.i]->hostMs) / (dtH * 10.0);
                r.wfiPerSec = dd(v.wfi, pv[v.i]->wfi) / dtH;
                r.wfiIdlePct = std::min(100.0, dd(v.wfiMs, pv[v.i]->wfiMs) / (dtH * 10.0));
                m_vcpuRate.insert(v.i, r);
            }
        }
    }
    const double t = m_hostT;
    push("host.footprint", t, h.num("host.footprint_mb"));
    if (h.num("host.avail_mb", -1) >= 0)
        push("host.avail", t, h.num("host.avail_mb"));
    buildCoreTable();
    set("host.ok", true);
    emit hostChanged();
}

} // namespace ins

// SPDX-License-Identifier: GPL-2.0-or-later
// Tests for every /proc and /sys parser, on the replay fixtures and on small inline samples.
#include "fsroot.h"
#include "procparse.h"

#include <QFile>
#include <QtTest>

using namespace ins;

class TstParsers : public QObject {
    Q_OBJECT
    static QByteArray fx(const QString &rel)
    {
        QFile f(QStringLiteral(FIXTURES "/replay/2/") + rel);
        return f.open(QIODevice::ReadOnly) ? f.readAll() : QByteArray();
    }

private slots:
    void fixturesExist() { QVERIFY(!fx("proc/stat").isEmpty()); }

    void stat()
    {
        StatInfo s;
        QVERIFY(parseStat(fx("proc/stat"), s));
        QCOMPARE(s.ids, (QVector<int>{0, 1, 2, 3, 5}));
        QCOMPARE(s.cpus.size(), 5);
        QVERIFY(s.all.user > 0 && s.all.idle > 0);
        QVERIFY(s.ctxt > 0 && s.intr > 0 && s.forks > 0);
        QVERIFY(s.cpus[1].total() > 0);
    }
    void statInline()
    {
        StatInfo s;
        QVERIFY(parseStat("cpu  10 1 2 30 4 5 6 7 8 9\ncpu0 1 2 3 4 5 6 7 8 9 10\nctxt 99\nprocs_running 3\nprocs_blocked 1\n", s));
        QCOMPARE(s.all.user, quint64(10));
        QCOMPARE(s.all.softirq, quint64(6));
        QCOMPARE(s.all.total(), quint64(10 + 1 + 2 + 30 + 4 + 5 + 6 + 7));
        QCOMPARE(s.cpus[0].guestNice, quint64(10));
        QCOMPARE(s.ctxt, quint64(99));
        QCOMPARE(s.running, 3);
        QCOMPARE(s.blocked, 1);
        // an old kernel gives fewer fields
        QVERIFY(parseStat("cpu  1 2 3 4\n", s));
        QCOMPARE(s.all.idle, quint64(4));
        QVERIFY(!parseStat("nothing here\n", s));
    }

    void meminfo()
    {
        auto m = parseMeminfo(fx("proc/meminfo"));
        QCOMPARE(m.value("MemTotal"), quint64(6190156));
        QVERIFY(m.value("MemAvailable") > 0);
        QVERIFY(m.contains("HugePages_Total"));
        auto k = parseMeminfo("Active(anon):   12 kB\nSwapTotal:       0 kB\n");
        QCOMPARE(k.value("Active(anon)"), quint64(12));
        QVERIFY(k.contains("SwapTotal"));
    }

    void diskstats()
    {
        DiskStat d;
        const QByteArray data = fx("proc/diskstats");
        QCOMPARE(findDisk(data), QByteArray("vda"));
        QVERIFY(parseDiskstats(data, "vda", d));
        QVERIFY(d.reads > 0 && d.readSectors > 0 && d.writes > 0 && d.ioMs > 0);
        QVERIFY(!parseDiskstats(data, "nope", d));
        QCOMPARE(findDisk("   8   0 sda 1 2 3 4 5 6 7 8 9 10 11\n   8   1 sda1 1 2 3 4 5 6 7 8 9 10 11\n"), QByteArray("sda"));
        QCOMPARE(findDisk("   7   0 loop0 0 0 0 0 0 0 0 0 0 0 0\n"), QByteArray());
        QCOMPARE(findDisk("259 0 nvme0n1 1 2 3 4 5 6 7 8 9 10 11\n259 1 nvme0n1p1 1 2 3 4 5 6 7 8 9 10 11\n"), QByteArray("nvme0n1"));
    }

    void diskstatsFlushFields()
    {
        // Linux 6.12: 11 basic, 4 discard and 2 flush numbers after the name
        const QByteArray modern = "253 0 vda 8823 3006 1067112 2694 439098 46805 4461805 180292 4 53361 199882 2275 0 32944939 155 32940 16755\n";
        DiskStat d;
        QVERIFY(parseDiskstats(modern, "vda", d));
        QCOMPARE(d.reads, quint64(8823));
        QCOMPARE(d.weightedMs, quint64(199882));
        QCOMPARE(d.inFlight, quint64(4));
        QCOMPARE(d.flushes, quint64(32940));
        QCOMPARE(d.flushMs, quint64(16755));
        // a 4.18 kernel has 4 discard numbers and no flush numbers, an old one 11 numbers only
        DiskStat o;
        QVERIFY(parseDiskstats("253 0 vda 8823 3006 1067112 2694 439098 46805 4461805 180292 0 53361 199882 2275 0 32944939 155\n", "vda", o));
        QCOMPARE(o.flushes, quint64(0));
        QCOMPARE(o.ioMs, quint64(53361));
        DiskStat e;
        QVERIFY(parseDiskstats("253 0 vda 8823 3006 1067112 2694 439098 46805 4461805 180292 0 53361 199882\n", "vda", e));
        QCOMPARE(e.flushes, quint64(0));
        QCOMPARE(e.weightedMs, quint64(199882));
        // the 14 field line of Linux 4.18 to 5.4
        DiskStat f;
        QVERIFY(parseDiskstats("8 0 sda 1 2 3 4 5 6 7 8 9 10 11 12 13 14\n", "sda", f));
        QCOMPARE(f.flushes, quint64(0));
        QVERIFY(!parseDiskstats("8 0 sda 1 2 3\n", "sda", f));
    }

    void resolveStaysInsideProcAndSys()
    {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        QDir(dir.path()).mkpath("proc/sub");
        QFile f(dir.path() + "/proc/sub/ok");
        QVERIFY(f.open(QIODevice::WriteOnly));
        f.write("x");
        f.close();
        QFile::link("/etc", dir.path() + "/proc/evil");
        QFile::link("sub/ok", dir.path() + "/proc/inner");
        const FsRoot fs(dir.path());
        QCOMPARE(fs.resolve("/proc/sub/ok"), QString("/proc/sub/ok"));
        QCOMPARE(fs.resolve("/proc/inner"), QString("/proc/sub/ok"));
        QCOMPARE(fs.resolve("/proc/evil"), QString());
        QCOMPARE(fs.resolve("/proc/../proc/evil/hostname"), QString());
        QCOMPARE(fs.resolve("/proc/sub/../../etc"), QString());
        QCOMPARE(fs.resolve("/proc/nothing"), QString());
    }

    void netdev()
    {
        NetStat n;
        const QByteArray data = fx("proc/net/dev");
        QCOMPARE(findNic(data), QByteArray("eth0"));
        QVERIFY(parseNetDev(data, "eth0", n));
        QVERIFY(n.rxBytes > 0 && n.txBytes > 0 && n.rxPackets > 0);
        QVERIFY(!parseNetDev(data, "wlan9", n));
        NetStat m;
        QVERIFY(parseNetDev("Inter-|\n face |\n  eth1: 100 2 3 4 0 0 0 0 500 6 7 8 0 0 0 0\n", "eth1", m));
        QCOMPARE(m.rxBytes, quint64(100));
        QCOMPARE(m.rxDrop, quint64(4));
        QCOMPARE(m.txBytes, quint64(500));
        QCOMPARE(m.txDrop, quint64(8));
    }

    void interrupts()
    {
        IrqTable t;
        QVERIFY(parseIrqTable(fx("proc/interrupts"), t));
        QCOMPARE(t.cpuIds, (QVector<int>{0, 1, 2, 3, 5}));
        QVERIFY(t.rows.size() > 10);
        const IrqRow *timer = nullptr, *ipi = nullptr;
        for (const IrqRow &r : t.rows) {
            if (r.label == "10")
                timer = &r;
            if (r.label == "IPI0")
                ipi = &r;
        }
        QVERIFY(timer && ipi);
        QCOMPARE(timer->counts.size(), 5);
        QVERIFY(timer->counts[0] > 0);
        QCOMPARE(timer->desc, QString("GICv3 27 Level arch_timer"));
        QCOMPARE(ipi->desc, QString("Rescheduling interrupts"));
    }
    void interruptsInline()
    {
        IrqTable t;
        QVERIFY(parseIrqTable("           CPU0       CPU1\n  1:        5          6   IO-APIC   1-edge      i8042\nERR:          0\n", t));
        QCOMPARE(t.rows.size(), 2);
        QCOMPARE(t.rows[0].counts, (QVector<quint64>{5, 6}));
        QCOMPARE(t.rows[0].desc, QString("IO-APIC 1-edge i8042"));
        QCOMPARE(t.rows[1].label, QString("ERR"));
        QCOMPARE(t.rows[1].counts, (QVector<quint64>{0, 0}));
        QVERIFY(!parseIrqTable("garbage\n", t));
    }
    void softirqs()
    {
        IrqTable t;
        QVERIFY(parseIrqTable(fx("proc/softirqs"), t));
        QCOMPARE(t.cpuIds, (QVector<int>{0, 1, 2, 3, 5}));
        bool timer = false;
        for (const IrqRow &r : t.rows)
            if (r.label == "TIMER") {
                timer = true;
                QCOMPARE(r.counts.size(), 5);
                QVERIFY(r.counts[0] > 0);
            }
        QVERIFY(timer);
    }

    void schedstat()
    {
        auto v = parseSchedstat(fx("proc/schedstat"));
        QCOMPARE(v.size(), 5);
        QCOMPARE(v[4].cpu, 5);
        QVERIFY(v[0].runNs > 0 && v[0].waitNs > 0 && v[0].timeslices > 0);
        auto w = parseSchedstat("version 15\ntimestamp 1\ncpu0 1 0 2 3 4 5 600 700 8\ndomain0 3f 0 0\n");
        QCOMPARE(w.size(), 1);
        QCOMPARE(w[0].yields, quint64(1));
        QCOMPARE(w[0].schedCount, quint64(2));
        QCOMPARE(w[0].goidle, quint64(3));
        QCOMPARE(w[0].ttwu, quint64(4));
        QCOMPARE(w[0].runNs, quint64(600));
        QCOMPARE(w[0].waitNs, quint64(700));
        QCOMPARE(w[0].timeslices, quint64(8));
    }

    void psi()
    {
        Psi p = parsePsi(fx("proc/pressure/cpu"));
        QVERIFY(p.valid && p.hasFull);
        QVERIFY(p.some.avg60 >= 0);
        Psi q = parsePsi("some avg10=1.50 avg60=2.25 avg300=3.00 total=12345\n");
        QVERIFY(q.valid);
        QVERIFY(!q.hasFull);
        QCOMPARE(q.some.avg10, 1.5);
        QCOMPARE(q.some.avg60, 2.25);
        QCOMPARE(q.some.avg300, 3.0);
        QCOMPARE(q.some.totalUs, quint64(12345));
        QVERIFY(!parsePsi("").valid);
    }

    void taskStat()
    {
        QByteArray d = fx("proc/200/task/200/stat");
        if (d.isEmpty()) {
            // pick any fixture thread
            const FsRoot fs(QStringLiteral(FIXTURES "/replay/2"));
            const QVector<int> pids = fs.numericDirs("/proc");
            QVERIFY(!pids.isEmpty());
            for (int pid : pids) {
                char p[64];
                snprintf(p, sizeof p, "/proc/%d/task/%d/stat", pid, pid);
                d = fs.read(p);
                if (!d.isEmpty())
                    break;
            }
        }
        TaskStat t;
        QVERIFY(parseTaskStat(d.constData(), d.size(), t));
        QVERIFY(t.tid > 0 && !t.comm.isEmpty());
        QVERIFY(t.processor >= 0 && t.processor < 6);
        QVERIFY(t.state != '?');
    }
    void taskStatInline()
    {
        // comm with spaces and brackets
        const QByteArray s = "42 (a b) c)) S 1 42 42 0 -1 4194560 100 0 7 0 500 250 0 0 20 -5 3 0 9000 123456 77 18446744073709551615 "
                             "0 0 0 0 0 0 0 0 0 0 0 0 17 4 9 2 0 0 0\n";
        TaskStat t;
        QVERIFY(parseTaskStat(s.constData(), s.size(), t));
        QCOMPARE(t.tid, 42);
        QCOMPARE(t.comm, QByteArray("a b) c)"));
        QCOMPARE(t.state, 'S');
        QCOMPARE(t.ppid, 1);
        QCOMPARE(t.minflt, quint64(100));
        QCOMPARE(t.majflt, quint64(7));
        QCOMPARE(t.utime, quint64(500));
        QCOMPARE(t.stime, quint64(250));
        QCOMPARE(t.priority, qint64(20));
        QCOMPARE(t.nice, qint64(-5));
        QCOMPARE(t.numThreads, qint64(3));
        QCOMPARE(t.startTime, quint64(9000));
        QCOMPARE(t.rssPages, quint64(77));
        QCOMPARE(t.processor, 4);
        QCOMPARE(t.rtPriority, 9);
        QCOMPARE(t.policy, 2);
        const QByteArray bad = "garbage";
        QVERIFY(!parseTaskStat(bad.constData(), bad.size(), t));
        const QByteArray cut = "1 (x) S 1 2 3\n";
        QVERIFY(!parseTaskStat(cut.constData(), cut.size(), t));
    }
    void taskStatus()
    {
        const QByteArray s = "Name:\tkwin_wayland\nTgid:\t258\nUid:\t1000\t1000\t1000\t1000\nVmRSS:\t  186400 kB\n"
                             "Cpus_allowed_list:\t0-5\nvoluntary_ctxt_switches:\t2640\nnonvoluntary_ctxt_switches:\t140\n";
        TaskStatus t;
        QVERIFY(parseTaskStatus(s.constData(), s.size(), t));
        QCOMPARE(t.name, QByteArray("kwin_wayland"));
        QCOMPARE(t.tgid, 258);
        QCOMPARE(t.uid, quint32(1000));
        QCOMPARE(t.vmRssKb, quint64(186400));
        QCOMPARE(t.cpusAllowed, QByteArray("0-5"));
        QCOMPARE(t.vol, quint64(2640));
        QCOMPARE(t.invol, quint64(140));
        // a kernel thread has no VmRSS
        TaskStatus k;
        const QByteArray ks = "Name:\tksoftirqd/0\nTgid:\t20\nUid:\t0\t0\t0\t0\nCpus_allowed_list:\t0\n";
        QVERIFY(parseTaskStatus(ks.constData(), ks.size(), k));
        QCOMPARE(k.vmRssKb, quint64(0));
        QVERIFY(!parseTaskStatus("x", 1, k));
    }

    void small()
    {
        LoadAvg l;
        QVERIFY(parseLoadavg("0.14 0.22 0.15 5/549 15\n", l));
        QCOMPARE(l.a1, 0.14);
        QCOMPARE(l.running, 5);
        QCOMPARE(l.total, 549);
        QVERIFY(!parseLoadavg("x\n", l));
        double idle = 0;
        QCOMPARE(parseUptime("123.45 678.90\n", &idle), 123.45);
        QCOMPARE(idle, 678.9);
        FileNr f;
        QVERIFY(parseFileNr("2272\t0\t9223372036854775807\n", f));
        QCOMPARE(f.allocated, quint64(2272));
        QVERIFY(!parseFileNr("", f));
        QCOMPARE(parseCpuList("0-2,5\n"), (QVector<int>{0, 1, 2, 5}));
        QCOMPARE(parseCpuList("0-3,5"), (QVector<int>{0, 1, 2, 3, 5}));
        QCOMPARE(parseCpuList(""), QVector<int>());
        QCOMPARE(parseInt("384\n"), qint64(384));
        QCOMPARE(parseInt("x", -7), qint64(-7));
        QCOMPARE(parseHex("0x1af4\n"), qint64(0x1af4));
        QCOMPARE(parseHex("107f"), qint64(0x107f));
        QCOMPARE(parseHex("zz"), qint64(-1));
        QCOMPARE(kindOfCapacity(1024, 1024), QString("big"));
        QCOMPARE(kindOfCapacity(384, 1024), QString("small"));
    }

    void sysfiles()
    {
        const FsRoot fs(QStringLiteral(FIXTURES "/replay/2"));
        QCOMPARE(parseCpuList(fs.read("/sys/devices/system/cpu/online")), (QVector<int>{0, 1, 2, 3, 5}));
        QCOMPARE(parseInt(fs.read("/sys/devices/system/cpu/cpu0/cpu_capacity")), qint64(1024));
        QCOMPARE(parseInt(fs.read("/sys/devices/system/cpu/cpu3/cpu_capacity")), qint64(384));
        QCOMPARE(parseInt(fs.read("/sys/devices/system/cpu/cpu4/online")), qint64(0));
        QCOMPARE(parseInt(fs.read("/sys/devices/system/cpu/cpu3/topology/cluster_id")), qint64(1));
        QCOMPARE(parseHex(fs.read("/sys/bus/pci/devices/0000:00:06.0/vendor")), qint64(0x1af4));
        QCOMPARE(parseHex(fs.read("/sys/bus/pci/devices/0000:00:06.0/device")), qint64(0x107f));
    }

    void fsroot()
    {
        FsRoot fs(QStringLiteral(FIXTURES "/replay"));
        QVERIFY(fs.replay());
        const QByteArray first = fs.read("/proc/uptime");
        QVERIFY(!first.isEmpty());
        bool wrapped = false;
        int steps = 0;
        while (!wrapped && steps++ < 20)
            wrapped = fs.advance();
        QVERIFY(wrapped);
        QCOMPARE(steps, 6);
        QCOMPARE(fs.read("/proc/uptime"), first);
        QVERIFY(fs.exists("/proc/stat"));
        QVERIFY(!fs.exists("/proc/nothing"));
        QVERIFY(fs.listDir("/sys/devices/system/cpu").contains("cpu5"));
        QVERIFY(fs.readLink("/proc/258/fd/8").startsWith("/dev/dri/"));
        char buf[64];
        QVERIFY(fs.readFile("/proc/nothing", buf, sizeof buf) < 0);
    }
};

QTEST_APPLESS_MAIN(TstParsers)
#include "tst_parsers.moc"

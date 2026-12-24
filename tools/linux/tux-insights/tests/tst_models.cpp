// SPDX-License-Identifier: GPL-2.0-or-later
// Tests for the table models, the number formats, and the controller on the replay data.
#include "controller.h"
#include "fmt.h"
#include "models.h"

#include <QElapsedTimer>
#include <QSignalSpy>
#include <QtTest>

using namespace ins;

static QVector<ThreadRow> manyThreads(int n)
{
    QVector<ThreadRow> v;
    for (int i = 0; i < n; ++i) {
        ThreadRow r;
        r.tid = 1000 + i;
        r.pid = 1000 + (i / 8) * 8;
        r.comm = QByteArray("thread") + QByteArray::number(i);
        r.procName = QByteArray("proc") + QByteArray::number(i / 8);
        r.state = i % 5 == 0 ? 'R' : 'S';
        r.cpu = i % 6;
        r.cpuPct = (i * 37) % 1000 / 10.0;
        r.nice = (i % 7) - 3;
        r.uclampMin = 0;
        r.uclampMax = 1024;
        r.volRate = i % 50;
        r.involRate = i % 9;
        r.affinity = "0-5";
        r.wchan = "futex_wait_queue";
        r.numThreads = 8;
        r.rssKb = 1000 + i;
        v.append(r);
    }
    return v;
}

class TstModels : public QObject {
    Q_OBJECT
private slots:
    void gridSortAndResize()
    {
        GridModel m;
        m.configure({"A", "B"}, 0, true);
        auto cell = [](const QString &t, double s) {
            Cell c;
            c.text = t;
            c.sort = s;
            return c;
        };
        m.setRows({{cell("x", 3), cell("p", 0)}, {cell("y", 1), cell("q", 0)}, {cell("z", 2), cell("r", 0)}});
        QCOMPARE(m.rowCount(), 3);
        QCOMPARE(m.data(m.index(0, 0), Qt::DisplayRole).toString(), QString("y"));
        m.sortBy(0);
        QCOMPARE(m.data(m.index(0, 0), Qt::DisplayRole).toString(), QString("x"));
        QVERIFY(!m.sortAscending());
        m.sortBy(1);
        QCOMPARE(m.sortColumn(), 1);
        QSignalSpy rows(&m, &QAbstractItemModel::rowsRemoved);
        QSignalSpy reset(&m, &QAbstractItemModel::modelReset);
        m.setRows({{cell("only", 1), cell("one", 1)}});
        QCOMPARE(m.rowCount(), 1);
        QCOMPARE(rows.count(), 1);
        QCOMPARE(reset.count(), 0);
        QVERIFY(m.hintChars(0) >= 4);
    }

    void threadModel()
    {
        ThreadModel m;
        m.setThreads(manyThreads(100));
        QCOMPARE(m.rowCount(), 100);
        QCOMPARE(m.columnCount(), 16);
        // default sort: CPU % descending
        double prev = 1e9;
        for (int r = 0; r < 100; ++r) {
            double v = m.data(m.index(r, 6), Qt::DisplayRole).toString().toDouble();
            QVERIFY(v <= prev);
            prev = v;
        }
        QCOMPARE(m.data(m.index(0, 4), BaseTable::TintRole).toString().isEmpty(), false);
        m.sortBy(0); // TID ascending
        QCOMPARE(m.data(m.index(0, 0), Qt::DisplayRole).toString(), QString("1000"));
        m.sortBy(0);
        QCOMPARE(m.data(m.index(0, 0), Qt::DisplayRole).toString(), QString("1099"));
        m.setFilter("thread42");
        QCOMPARE(m.rowCount(), 1);
        QCOMPARE(m.data(m.index(0, 3), Qt::DisplayRole).toString(), QString("thread42"));
        m.setFilter("proc3");
        QCOMPARE(m.rowCount(), 8);
        m.setFilter("");
        QCOMPARE(m.rowCount(), 100);
        QCOMPARE(m.total(), 100);
        QCOMPARE(m.data(m.index(0, 8), Qt::DisplayRole).toString(), QString("OTHER"));
    }

    void rowKeysFindTheRowAfterASort()
    {
        ThreadModel m;
        m.setThreads(manyThreads(100));
        const QString key = m.rowKey(0);
        const QVariantList f = m.fields(0);
        QCOMPARE(f.size(), m.columnCount());
        QCOMPARE(f[0].toMap()["l"].toString(), QString("TID"));
        m.setSort(0, false);
        QCOMPARE(m.sortColumn(), 0);
        QCOMPARE(m.sortAscending(), false);
        const int r = m.rowForKey(key);
        QVERIFY(r >= 0);
        QCOMPARE(m.fields(r)[0].toMap()["v"], f[0].toMap()["v"]);
        m.setFilter("no such thread");
        QCOMPARE(m.rowForKey(key), -1);
        QVERIFY(m.fields(0).isEmpty());

        // a process and its main thread have the same ID
        ProcessModel p;
        p.setThreads(manyThreads(8));
        p.toggle(0);
        QCOMPARE(p.rowForKey(p.rowKey(0)), 0);
        for (int i = 1; i < p.rowCount(); ++i)
            QCOMPARE(p.rowForKey(p.rowKey(i)), i);
    }

    void threadModelIsFastWith2000Threads()
    {
        ThreadModel m;
        auto t = manyThreads(2000);
        QElapsedTimer timer;
        timer.start();
        for (int i = 0; i < 20; ++i)
            m.setThreads(t);
        const qint64 ms = timer.elapsed();
        QCOMPARE(m.rowCount(), 2000);
        qInfo() << "20 updates of 2000 threads:" << ms << "ms";
        QVERIFY2(ms < 4000, "an update of 2000 threads must stay far below a second");
        // a model reading all cells of a screenful
        timer.restart();
        for (int r = 0; r < 40; ++r)
            for (int c = 0; c < m.columnCount(); ++c)
                m.data(m.index(r, c), Qt::DisplayRole);
        QVERIFY(timer.elapsed() < 100);
    }

    void processModel()
    {
        ProcessModel m;
        m.setThreads(manyThreads(80));
        QCOMPARE(m.rowCount(), 10); // 80 threads in groups of 8
        QCOMPARE(m.data(m.index(0, 6), Qt::DisplayRole).toString(), QString("8"));
        QVERIFY(m.data(m.index(0, 0), BaseTable::ExpandableRole).toBool());
        QVERIFY(!m.data(m.index(0, 0), BaseTable::ExpandedRole).toBool());
        m.toggle(0);
        QCOMPARE(m.rowCount(), 18);
        QCOMPARE(m.data(m.index(1, 0), BaseTable::DepthRole).toInt(), 1);
        QVERIFY(m.data(m.index(0, 0), BaseTable::ExpandedRole).toBool());
        m.toggle(1); // a thread row does nothing
        QCOMPARE(m.rowCount(), 18);
        m.toggle(0);
        QCOMPARE(m.rowCount(), 10);
        // the open process stays open over an update
        m.toggle(2);
        QCOMPARE(m.rowCount(), 18);
        m.setThreads(manyThreads(80));
        QCOMPARE(m.rowCount(), 18);
        m.sortBy(0);
        QCOMPARE(m.sortColumn(), 0);
    }

    void formats()
    {
        QCOMPARE(Fmt::pct(12.3), QString("12%"));
        QCOMPARE(Fmt::pct(3.14), QString("3.1%"));
        QCOMPARE(Fmt::pct(0), QString("0%"));
        QCOMPARE(Fmt::bytes(1500000000), QString("1.5 GB"));
        QCOMPARE(Fmt::bytes(999), QString("999 B"));
        QCOMPARE(Fmt::kb(1000), QString("1.0 MB"));
        QCOMPARE(Fmt::bitsPerSec(15000), QString("120.0 kbps"));
        QCOMPARE(Fmt::duration(90061), QString("1 d 01:01:01"));
        QCOMPARE(Fmt::duration(3725), QString("01:02:05"));
        QCOMPARE(Fmt::raw(1234567), QString("1,234,567"));
        QCOMPARE(Fmt::rate(9100000), QString("9.1 M/s"));
        QCOMPARE(Fmt::rate(4100), QString("4.1 k/s"));
        QCOMPARE(Fmt::rate(42), QString("42 /s"));
        QCOMPARE(Fmt::ms(812), QString("812 ms"));
        QCOMPARE(Fmt::ms(1500), QString("1.50 s"));
    }

    void controllerOnReplay()
    {
        qputenv("TUX_INSIGHTS_INTERVAL_MS", "40");
        FsRoot fs(QStringLiteral(FIXTURES "/replay"));
        Controller c(fs, QStringLiteral(FIXTURES "/replay-host"));
        c.setView(0, "details");
        QSignalSpy host(&c, &Controller::hostChanged);
        QTRY_VERIFY_WITH_TIMEOUT(host.count() >= 8, 10000);
        QTRY_VERIFY_WITH_TIMEOUT(c.value("cpu.util").isValid(), 5000);

        const double util = c.value("cpu.util").toDouble();
        QVERIFY(util >= 0 && util <= 100);
        QVERIFY(c.hostOk());
        QCOMPARE(c.value("host.ok").toBool(), true);
        QCOMPARE(c.value("cpu.count").toInt(), 6);
        QCOMPARE(c.value("cpu.big").toInt(), 2);
        QCOMPARE(c.value("cpu.small").toInt(), 4);
        QCOMPARE(c.value("cpu.capSmall").toInt(), 384);
        QCOMPARE(c.value("h.host.model").toString(), QString("iPhone19,2"));
        QVERIFY(c.value("r.engine.blocks_run").toDouble() > 1e6);
        QVERIFY(c.value("mem.total").toDouble() > 1e6);
        QVERIFY(c.value("mem.usedPct").toDouble() > 0);
        QVERIFY(c.value("disk.present").toBool());
        QCOMPARE(c.value("disk.name").toString(), QString("vda"));
        QVERIFY(c.value("net.rxBps").toDouble() >= 0);
        QVERIFY(c.value("gpu.busyPct").toDouble() >= 0);
        QCOMPARE(c.value("sys.possible").toString(), QString("0-5"));

        auto *cores = qobject_cast<GridModel *>(c.cores());
        QCOMPARE(cores->rowCount(), 6);
        QCOMPARE(cores->data(cores->index(4, 3), Qt::DisplayRole).toString(), QString("No"));
        QCOMPARE(cores->data(cores->index(4, 12), Qt::DisplayRole).toString(), QString("off"));
        QCOMPARE(cores->data(cores->index(0, 1), Qt::DisplayRole).toString(), QString("big"));
        QCOMPARE(cores->data(cores->index(3, 1), Qt::DisplayRole).toString(), QString("small"));

        QTRY_VERIFY_WITH_TIMEOUT(qobject_cast<ThreadModel *>(c.threads())->rowCount() > 50, 5000);
        QVERIFY(qobject_cast<ProcessModel *>(c.processes())->rowCount() > 10);
        QVERIFY(qobject_cast<GridModel *>(c.hostThreads())->rowCount() >= 10);
        auto *s = qobject_cast<SeriesBuf *>(c.series("cpu"));
        QVERIFY(s->count() >= 5);
        // time only moves forward, also over the end of the replay
        const auto &pts = s->points();
        for (int i = 1; i < pts.size(); ++i)
            QVERIFY(pts[i].t > pts[i - 1].t);

        c.setView(3, "");
        QTRY_VERIFY_WITH_TIMEOUT(qobject_cast<GridModel *>(c.interrupts())->rowCount() > 10, 5000);
        QVERIFY(qobject_cast<GridModel *>(c.softirqs())->rowCount() > 5);
        QTRY_COMPARE_WITH_TIMEOUT(qobject_cast<GridModel *>(c.sched())->rowCount(), 5, 5000);
        QTRY_COMPARE_WITH_TIMEOUT(qobject_cast<GridModel *>(c.topology())->rowCount(), 6, 5000);
        c.setView(0, "gpu");
        QTRY_VERIFY_WITH_TIMEOUT(c.gpuProcs().size() >= 3, 5000);
        QVERIFY(c.videoProcs().size() >= 1);
        QSignalSpy file(&c, &Controller::fileRead);
        auto ask = [&](const QString &p) {
            file.clear();
            c.readFile(p);
            [&] { QTRY_VERIFY_WITH_TIMEOUT(file.count() == 1, 5000); }();
            return file.last().at(1).toString();
        };
        QVERIFY(ask("/proc/stat").startsWith("cpu"));
        QVERIFY(ask("/etc/passwd").contains("Only"));
        QVERIFY(ask("/proc/../etc/passwd").contains("Only"));
        QVERIFY(ask("/proc/nothing").contains("No such file"));
        QVERIFY(ask("/proc/258/fd/8").contains("No such file")); // a link to /dev/dri leaves /proc
    }

    void controllerWithoutHost()
    {
        qputenv("TUX_INSIGHTS_INTERVAL_MS", "40");
        FsRoot fs(QStringLiteral(FIXTURES "/replay"));
        Controller c(fs, QStringLiteral(FIXTURES "/no-such-host-file.json"));
        QTRY_VERIFY_WITH_TIMEOUT(c.value("cpu.util").isValid(), 5000);
        QVERIFY(!c.hostOk());
        QCOMPARE(c.value("host.ok").toBool(), false);
        auto *cores = qobject_cast<GridModel *>(c.cores());
        QTRY_COMPARE_WITH_TIMEOUT(cores->rowCount(), 6, 5000);
        // guest columns work, host columns say so
        QVERIFY(cores->data(cores->index(0, 4), Qt::DisplayRole).toString() != "-");
        QCOMPARE(cores->data(cores->index(0, 12), Qt::DisplayRole).toString(), QString("-"));
        QCOMPARE(cores->data(cores->index(0, 12), BaseTable::TipRole).toString(), QString("Not available"));
    }
};

QTEST_MAIN(TstModels)
#include "tst_models.moc"

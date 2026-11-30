// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <QByteArray>
#include <QMap>
#include <QString>
#include <QVector>

// Parsers for /proc and /sys files. Pure functions on file contents, so tests run on fixtures.
namespace ins {

struct CpuTimes {
    quint64 user = 0, nice = 0, system = 0, idle = 0, iowait = 0, irq = 0, softirq = 0, steal = 0, guest = 0, guestNice = 0;
    // guest time is already inside user and nice
    quint64 total() const { return user + nice + system + idle + iowait + irq + softirq + steal; }
};

struct StatInfo {
    CpuTimes all;
    QVector<int> ids;
    QVector<CpuTimes> cpus;
    quint64 ctxt = 0, intr = 0, softirq = 0, forks = 0;
    int running = 0, blocked = 0;
};
bool parseStat(const QByteArray &data, StatInfo &out);

// Values in kB, keyed by field name without the colon.
QMap<QByteArray, quint64> parseMeminfo(const QByteArray &data);

struct DiskStat {
    quint64 reads = 0, readsMerged = 0, readSectors = 0, readMs = 0;
    quint64 writes = 0, writesMerged = 0, writeSectors = 0, writeMs = 0;
    quint64 inFlight = 0, ioMs = 0, weightedMs = 0;
    quint64 flushes = 0, flushMs = 0;
};
bool parseDiskstats(const QByteArray &data, const QByteArray &dev, DiskStat &out);
// First whole disk of a likely type (vda, sda, nvme0n1, mmcblk0), "" if none.
QByteArray findDisk(const QByteArray &diskstats);

struct NetStat {
    quint64 rxBytes = 0, rxPackets = 0, rxErrs = 0, rxDrop = 0;
    quint64 txBytes = 0, txPackets = 0, txErrs = 0, txDrop = 0;
};
bool parseNetDev(const QByteArray &data, const QByteArray &dev, NetStat &out);
QByteArray findNic(const QByteArray &netdev);

struct IrqRow {
    QString label;
    QVector<quint64> counts;
    QString desc;
};
struct IrqTable {
    QVector<int> cpuIds;
    QVector<IrqRow> rows;
};
bool parseIrqTable(const QByteArray &data, IrqTable &out);

struct SchedCpu {
    int cpu = -1;
    quint64 yields = 0, schedCount = 0, goidle = 0, ttwu = 0, runNs = 0, waitNs = 0, timeslices = 0;
};
QVector<SchedCpu> parseSchedstat(const QByteArray &data);

struct PsiLine {
    double avg10 = 0, avg60 = 0, avg300 = 0;
    quint64 totalUs = 0;
};
struct Psi {
    bool valid = false;
    bool hasFull = false;
    PsiLine some, full;
};
Psi parsePsi(const QByteArray &data);

struct TaskStat {
    int tid = 0;
    QByteArray comm;
    char state = '?';
    int ppid = 0;
    quint64 utime = 0, stime = 0, minflt = 0, majflt = 0;
    qint64 priority = 0, nice = 0, numThreads = 0;
    quint64 startTime = 0, rssPages = 0;
    int processor = -1, rtPriority = 0, policy = 0;
};
bool parseTaskStat(const char *data, int len, TaskStat &out);

struct TaskStatus {
    QByteArray name;
    int tgid = 0;
    quint32 uid = 0;
    quint64 vol = 0, invol = 0;
    QByteArray cpusAllowed;
    quint64 vmRssKb = 0;
};
bool parseTaskStatus(const char *data, int len, TaskStatus &out);

struct LoadAvg {
    double a1 = 0, a5 = 0, a15 = 0;
    int running = 0, total = 0;
};
bool parseLoadavg(const QByteArray &data, LoadAvg &out);
double parseUptime(const QByteArray &data, double *idle = nullptr);

struct FileNr {
    quint64 allocated = 0, max = 0;
};
bool parseFileNr(const QByteArray &data, FileNr &out);

// "0-1,4" -> 0 1 4
QVector<int> parseCpuList(const QByteArray &data);
qint64 parseInt(const QByteArray &data, qint64 dflt = -1);
// "0x1af4" or "1af4" -> value
qint64 parseHex(const QByteArray &data);

QString kindOfCapacity(int capacity, int maxCapacity);

} // namespace ins

// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include "fsroot.h"
#include "hostparse.h"
#include "procparse.h"

#include <QHash>
#include <QMetaType>
#include <QObject>
#include <QTimer>
#include <atomic>

class QNetworkAccessManager;
class QNetworkReply;

namespace ins {

struct ThreadRow {
    int tid = 0, pid = 0, ppid = 0;
    QByteArray comm, procName;
    char state = '?';
    int cpu = -1;
    double cpuPct = 0;
    int nice = 0, policy = 0, rtPrio = 0, prio = 0;
    int uclampMin = -1, uclampMax = -1;
    double volRate = 0, involRate = 0;
    quint64 vol = 0, invol = 0;
    QByteArray affinity, wchan;
    quint64 rssKb = 0;
    quint32 uid = 0;
    int numThreads = 0;
    quint64 ticks = 0;
};

struct CpuSys {
    int id = 0;
    bool online = true;
    int capacity = 0;
    int core = -1, cluster = -1, package = -1;
    QString clusterCpus;
};

struct DriProc {
    int pid = 0;
    QString name, node;
    bool va = false;
};

struct Snapshot {
    double t = 0;
    int seq = 0;
    bool reset = false; // a replay went back to its first snapshot: no rates from this one
    double uptime = 0;
    StatInfo stat;
    QMap<QByteArray, quint64> mem;
    bool hasDisk = false;
    QString diskName;
    DiskStat disk;
    bool hasNet = false;
    QString nicName;
    NetStat net;
    Psi psiCpu, psiIo, psiMem;
    LoadAvg load;
    FileNr files;
    int processes = 0;
    bool hasKernel = false;
    IrqTable irq, softirq;
    QVector<SchedCpu> sched;
    QVector<CpuSys> cpuSys;
    QString online, possible, present, kernel;
    bool hasThreads = false;
    QVector<ThreadRow> threads;
    bool hasGpu = false;
    QVector<DriProc> dri;
    bool hvcodec = false;
    long clkTck = 100;
    long pageSize = 4096;
};

enum Want { WantThreads = 1, WantGpu = 2, WantKernel = 4 };

// Runs on its own thread. One sample every second, five seconds while the window is hidden.
class Sampler : public QObject {
    Q_OBJECT
public:
    Sampler(const FsRoot &fs, const QString &hostSource);
    ~Sampler() override;

public slots:
    void start();
    void setHidden(bool hidden);
    void setWants(int wants);
    void setDetail(bool on);
    void sampleNow();
    void readRaw(const QString &path);

signals:
    void snapshotReady(ins::Snapshot s);
    void hostReady(ins::HostData h);
    void rawReady(QString path, QString text);

private:
    void tick();
    Snapshot collect();
    void scanThreads(Snapshot &s, double now);
    void scanDri(Snapshot &s, const QVector<int> &pids);
    void readSys(Snapshot &s);
    void fetchHost();
    void hostDone(const QByteArray &body, bool ok);

    struct Cache {
        quint64 ticks = 0;
        double t = 0;
        quint64 vol = 0, invol = 0;
        double tStatus = 0;
        double volRate = 0, involRate = 0;
        double pct = 0;
        quint32 uid = 0;
        QByteArray affinity, wchan;
        int uclampMin = -1, uclampMax = -1;
        quint64 gen = 0;
        bool seen = false;
    };

    FsRoot m_fs;
    QString m_hostSource;
    QTimer *m_timer = nullptr;
    QNetworkAccessManager *m_net = nullptr;
    std::atomic<int> m_wants{0};
    std::atomic<bool> m_detail{false};
    bool m_hidden = false;
    int m_seq = 0;
    quint64 m_gen = 0;
    int m_interval = 1000;
    QHash<int, Cache> m_cache;
    QHash<int, bool> m_vaCache;
    QByteArray m_disk, m_nic;
    QVector<CpuSys> m_cpuSys;
    QString m_online, m_possible, m_present, m_kernel;
    bool m_hvcodec = false;
    int m_sysAge = 1000;
    bool m_hostBusy = false;
    int m_hostFails = 0;
    int m_hostSkip = 0;
    int m_hostIndex = 0;
    bool m_hostReset = false;
    long m_clkTck = 100, m_pageSize = 4096;
    double m_vt = 0, m_lastUp = 0;
};

} // namespace ins

Q_DECLARE_METATYPE(ins::Snapshot)
Q_DECLARE_METATYPE(ins::HostData)

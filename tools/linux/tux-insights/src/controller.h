// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include "fsroot.h"
#include "graph.h"
#include "models.h"
#include "sampler.h"

#include <QHash>
#include <QObject>
#include <QQmlPropertyMap>
#include <QThread>
#include <QVariantList>

namespace ins {

// Turns samples into the numbers the UI shows: rates, percentages, tables and 60 s series.
// Everything here runs on the UI thread and is cheap; the file reads are in the Sampler.
class Controller : public QObject {
    Q_OBJECT
    Q_PROPERTY(QObject *m READ metrics CONSTANT)
    Q_PROPERTY(bool hostOk READ hostOk NOTIFY hostChanged)
    Q_PROPERTY(bool detail READ detail WRITE setDetail NOTIFY detailChanged)
    Q_PROPERTY(QString hostJson READ hostJson NOTIFY hostChanged)
    Q_PROPERTY(QObject *threads READ threads CONSTANT)
    Q_PROPERTY(QObject *processes READ processes CONSTANT)
    Q_PROPERTY(QObject *cores READ cores CONSTANT)
    Q_PROPERTY(QObject *hostThreads READ hostThreads CONSTANT)
    Q_PROPERTY(QObject *interrupts READ interrupts CONSTANT)
    Q_PROPERTY(QObject *softirqs READ softirqs CONSTANT)
    Q_PROPERTY(QObject *sched READ sched CONSTANT)
    Q_PROPERTY(QObject *topology READ topology CONSTANT)
    Q_PROPERTY(QVariantList cpus READ cpus NOTIFY cpusChanged)
    Q_PROPERTY(QVariantList gpuProcs READ gpuProcs NOTIFY procsChanged)
    Q_PROPERTY(QVariantList videoProcs READ videoProcs NOTIFY procsChanged)
    Q_PROPERTY(QStringList rawFiles READ rawFiles CONSTANT)
public:
    Controller(const FsRoot &fs, const QString &hostSource, QObject *parent = nullptr);
    ~Controller() override;

    QObject *metrics() { return &m_map; }
    bool hostOk() const { return m_host.valid; }
    bool detail() const { return m_detail; }
    void setDetail(bool on);
    QString hostJson() const { return QString::fromUtf8(m_host.pretty); }
    QObject *threads() { return &m_threads; }
    QObject *processes() { return &m_procs; }
    QObject *cores() { return &m_cores; }
    QObject *hostThreads() { return &m_hostThreads; }
    QObject *interrupts() { return &m_irq; }
    QObject *softirqs() { return &m_softirq; }
    QObject *sched() { return &m_sched; }
    QObject *topology() { return &m_topo; }
    QVariantList cpus() const { return m_cpuList; }
    QVariantList gpuProcs() const { return m_gpuProcs; }
    QVariantList videoProcs() const { return m_videoProcs; }
    QStringList rawFiles() const;

    Q_INVOKABLE QObject *series(const QString &name);
    // tab: 0 Task Manager 1 Engine 2 Host 3 Kernel 4 Raw. page: the Task Manager page.
    Q_INVOKABLE void setView(int tab, const QString &page);
    Q_INVOKABLE void setHidden(bool hidden);
    // The answer comes as fileRead(); the read runs on the sampler thread.
    Q_INVOKABLE void readFile(const QString &path);
    Q_INVOKABLE QString thermalText(int v) const;

    // For tests
    void ingest(const Snapshot &s);
    void ingestHost(const HostData &h);
    QVariant value(const QString &key) const { return m_map.value(QString(key).replace('.', '_')); }

signals:
    void hostChanged();
    void detailChanged();
    void cpusChanged();
    void procsChanged();
    void fileRead(const QString &path, const QString &text);

private:
    void set(const QString &key, const QVariant &v);
    void push(const QString &name, double t, double v);
    void guestRates(const Snapshot &s, const Snapshot &p, double dt);
    void buildCoreTable();
    void buildKernelTables(const Snapshot &s, const Snapshot &p, double dt);

    FsRoot m_fs;
    QThread m_thread;
    Sampler *m_sampler = nullptr;
    QQmlPropertyMap m_map;
    QHash<QString, SeriesBuf *> m_series;
    Snapshot m_prev;
    bool m_havePrev = false;
    HostData m_host, m_hostPrev;
    bool m_detail = false;
    ThreadModel m_threads;
    ProcessModel m_procs;
    GridModel m_cores, m_hostThreads, m_irq, m_softirq, m_sched, m_topo;
    QVariantList m_cpuList, m_gpuProcs, m_videoProcs;
    // Latest host rates by guest CPU number
    struct VcpuRate {
        double hostPct = 0, wfiPerSec = 0, wfiIdlePct = 0;
    };
    QHash<int, VcpuRate> m_vcpuRate;
    struct CpuPct {
        double user = 0, sys = 0, irq = 0, soft = 0, iow = 0, idle = 0, util = 0;
        bool present = false;
    };
    QHash<int, CpuPct> m_cpuPct;
    double m_hostT = 0;
    Snapshot m_last;
    bool m_haveLast = false;
};

} // namespace ins

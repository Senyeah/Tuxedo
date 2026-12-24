// SPDX-License-Identifier: GPL-2.0-or-later
#include "models.h"

#include "fmt.h"

#include <QMutex>
#include <algorithm>
#include <pwd.h>
#include <unistd.h>

namespace ins {

QString userName(quint32 uid)
{
    static QHash<quint32, QString> cache;
    static QMutex lock;
    QMutexLocker l(&lock);
    auto it = cache.constFind(uid);
    if (it != cache.constEnd())
        return *it;
    QString n;
    struct passwd pw, *res = nullptr;
    char buf[1024];
    if (getpwuid_r(uid, &pw, buf, sizeof buf, &res) == 0 && res)
        n = QString::fromLocal8Bit(pw.pw_name);
    else
        n = QString::number(uid);
    cache.insert(uid, n);
    return n;
}

QString stateName(char s)
{
    switch (s) {
    case 'R': return QStringLiteral("Running");
    case 'S': return QStringLiteral("Sleeping");
    case 'D': return QStringLiteral("Disk sleep");
    case 'I': return QStringLiteral("Idle");
    case 'T': return QStringLiteral("Stopped");
    case 't': return QStringLiteral("Tracing stop");
    case 'Z': return QStringLiteral("Zombie");
    case 'X': return QStringLiteral("Dead");
    case 'P': return QStringLiteral("Parked");
    default: return QString(QChar(s));
    }
}

static QString stateTint(char s)
{
    switch (s) {
    case 'R': return QStringLiteral("ok");
    case 'D': return QStringLiteral("warn");
    case 'Z':
    case 'X': return QStringLiteral("bad");
    case 'T':
    case 't': return QStringLiteral("info");
    default: return QStringLiteral("dim");
    }
}

static QString policyName(int p)
{
    switch (p) {
    case 0: return QStringLiteral("OTHER");
    case 1: return QStringLiteral("FIFO");
    case 2: return QStringLiteral("RR");
    case 3: return QStringLiteral("BATCH");
    case 5: return QStringLiteral("IDLE");
    case 6: return QStringLiteral("DEADLINE");
    case 7: return QStringLiteral("EXT");
    default: return QString::number(p);
    }
}

// ---- BaseTable

QVariant BaseTable::headerData(int section, Qt::Orientation o, int role) const
{
    if (o != Qt::Horizontal || section < 0 || section >= m_headers.size())
        return {};
    if (role == Qt::DisplayRole)
        return m_headers.at(section);
    return {};
}

QHash<int, QByteArray> BaseTable::roleNames() const
{
    return {{Qt::DisplayRole, "display"}, {AlignRole, "align"}, {TintRole, "tint"},         {HeatRole, "heat"},
            {TipRole, "tip"},             {DepthRole, "depth"}, {ExpandableRole, "expandable"}, {ExpandedRole, "expanded"},
            {ChipRole, "chip"}};
}

void BaseTable::setHeaders(const QStringList &h, int defaultSortCol, bool asc)
{
    beginResetModel();
    m_headers = h;
    m_chars.assign(h.size(), 4);
    for (int i = 0; i < h.size(); ++i)
        m_chars[i] = int(h.at(i).size()) + 1;
    m_sortCol = defaultSortCol;
    m_asc = asc;
    m_rows = 0;
    endResetModel();
}

void BaseTable::noteChars(int col, int n)
{
    if (col >= 0 && col < m_chars.size() && n > m_chars[col]) {
        m_chars[col] = qMin(n, 60);
        ++m_hintVersion;
    }
}

void BaseTable::sortBy(int col)
{
    setSort(col, col == m_sortCol ? !m_asc : true);
}

void BaseTable::setSort(int col, bool asc)
{
    if (col < 0 || col >= m_headers.size())
        return;
    m_sortCol = col;
    m_asc = asc;
    emit sortChanged();
    resort();
}

QVariantList BaseTable::fields(int row) const
{
    QVariantList out;
    if (row < 0 || row >= m_rows)
        return out;
    for (int c = 0; c < m_headers.size(); ++c) {
        const QModelIndex i = index(row, c);
        const QString v = data(i, Qt::DisplayRole).toString();
        if (!v.isEmpty())
            out.append(QVariantMap{{"l", m_headers.at(c)}, {"v", v}, {"t", data(i, TipRole).toString()}, {"c", data(i, TintRole).toString()}});
    }
    return out;
}

// The depth tells a process from its main thread, which has the same ID
QString BaseTable::rowKey(int row) const
{
    if (row < 0 || row >= m_rows)
        return {};
    const QModelIndex i = index(row, m_keyCol);
    return QString::number(data(i, DepthRole).toInt()) + QLatin1Char(':') + data(i, Qt::DisplayRole).toString();
}

int BaseTable::rowForKey(const QString &key) const
{
    for (int r = 0; r < m_rows; ++r)
        if (rowKey(r) == key)
            return r;
    return -1;
}

void BaseTable::resizeRows(int n)
{
    if (n > m_rows) {
        beginInsertRows({}, m_rows, n - 1);
        m_rows = n;
        endInsertRows();
        emit countChanged();
    } else if (n < m_rows) {
        beginRemoveRows({}, n, m_rows - 1);
        m_rows = n;
        endRemoveRows();
        emit countChanged();
    }
}

void BaseTable::touchAll()
{
    if (m_rows > 0 && !m_headers.isEmpty())
        emit dataChanged(index(0, 0), index(m_rows - 1, m_headers.size() - 1));
    if (m_hintVersion != m_hintEmitted) {
        m_hintEmitted = m_hintVersion;
        emit hintsChanged();
    }
}

// ---- GridModel

void GridModel::configure(const QStringList &headers, int sortCol, bool asc)
{
    if (headers == m_headers)
        return;
    m_data.clear();
    setHeaders(headers, sortCol, asc);
}

void GridModel::setRows(QVector<QVector<Cell>> rows)
{
    m_data = std::move(rows);
    for (const auto &r : std::as_const(m_data))
        for (int c = 0; c < r.size(); ++c)
            noteChars(c, int(r[c].text.size()) + 1);
    resort();
}

void GridModel::resort()
{
    const int col = m_sortCol;
    const bool asc = m_asc;
    if (col >= 0) {
        std::stable_sort(m_data.begin(), m_data.end(), [&](const QVector<Cell> &a, const QVector<Cell> &b) {
            if (col >= a.size() || col >= b.size())
                return false;
            const Cell &x = a[col], &y = b[col];
            if (x.sort != y.sort)
                return asc ? x.sort < y.sort : x.sort > y.sort;
            int c = QString::compare(x.text, y.text, Qt::CaseInsensitive);
            return asc ? c < 0 : c > 0;
        });
    }
    resizeRows(m_data.size());
    touchAll();
}

QVariant GridModel::data(const QModelIndex &i, int role) const
{
    if (!i.isValid() || i.row() >= m_data.size() || i.column() >= m_data[i.row()].size())
        return {};
    const Cell &c = m_data[i.row()][i.column()];
    switch (role) {
    case Qt::DisplayRole: return c.text;
    case AlignRole: return c.right ? Qt::AlignRight : Qt::AlignLeft;
    case TintRole: return c.tint;
    case HeatRole: return c.heat;
    case TipRole: return c.tip;
    case ChipRole: return c.chip;
    case DepthRole: return 0;
    default: return {};
    }
}

// ---- ThreadModel

enum ThreadCol { TTid, TPid, TProc, TName, TState, TCpu, TPct, TNice, TPolicy, TRt, TUmin, TUmax, TVol, TInvol, TAff, TWchan, TCount };

ThreadModel::ThreadModel(QObject *parent) : BaseTable(parent)
{
    setHeaders({"TID", "PID", "Process", "Thread", "State", "CPU", "CPU %", "Nice", "Policy", "RT prio", "Uclamp min",
                "Uclamp max", "Vol/s", "Invol/s", "Affinity", "Wait channel"},
               TPct, false);
    const int w[TCount] = {7, 7, 16, 16, 10, 5, 8, 6, 8, 8, 11, 11, 7, 8, 9, 20};
    for (int i = 0; i < TCount; ++i)
        m_chars[i] = w[i];
    setHeaderTips({"Thread ID", "Process ID", "Name of the process", "Name of the thread", "Scheduler state",
                   "vCPU that ran the thread last", "Share of one vCPU in the last sample", "Nice value",
                   "Scheduling policy", "Real-time priority", "Lower bound of the utilization that the scheduler sees",
                   "Upper bound of the utilization that the scheduler sees",
                   "Voluntary context switches per second", "Involuntary context switches per second",
                   "CPU affinity mask", "Kernel function that the thread sleeps in"});
}

void ThreadModel::setThreads(const QVector<ThreadRow> &t)
{
    m_all = t;
    emit totalChanged();
    resort();
}

void ThreadModel::setFilter(const QString &f)
{
    if (f == m_filter)
        return;
    m_filter = f;
    emit filterChanged();
    resort();
}

static bool isTextCol(int c)
{
    return c == TProc || c == TName || c == TState || c == TPolicy || c == TAff || c == TWchan;
}

static double numKey(const ThreadRow &r, int c)
{
    switch (c) {
    case TTid: return r.tid;
    case TPid: return r.pid;
    case TCpu: return r.cpu;
    case TPct: return r.cpuPct;
    case TNice: return r.nice;
    case TRt: return r.rtPrio;
    case TUmin: return r.uclampMin;
    case TUmax: return r.uclampMax;
    case TVol: return r.volRate;
    case TInvol: return r.involRate;
    default: return 0;
    }
}

static QByteArray textKey(const ThreadRow &r, int c)
{
    switch (c) {
    case TProc: return r.procName.toLower();
    case TName: return r.comm.toLower();
    case TState: return QByteArray(1, r.state);
    case TPolicy: return policyName(r.policy).toLatin1();
    case TAff: return r.affinity;
    case TWchan: return r.wchan;
    default: return {};
    }
}

void ThreadModel::resort()
{
    m_view.clear();
    m_view.reserve(m_all.size());
    const QByteArray f = m_filter.trimmed().toLower().toUtf8();
    for (int i = 0; i < m_all.size(); ++i) {
        const ThreadRow &r = m_all[i];
        if (!f.isEmpty()) {
            if (!(r.procName.toLower().contains(f) || r.comm.toLower().contains(f) || r.wchan.contains(f) ||
                  QByteArray::number(r.tid).contains(f) || QByteArray::number(r.pid).contains(f)))
                continue;
        }
        m_view.append(i);
    }
    const int col = m_sortCol;
    const bool asc = m_asc;
    if (isTextCol(col)) {
        std::stable_sort(m_view.begin(), m_view.end(), [&](int a, int b) {
            QByteArray x = textKey(m_all[a], col), y = textKey(m_all[b], col);
            return asc ? x < y : x > y;
        });
    } else {
        std::stable_sort(m_view.begin(), m_view.end(), [&](int a, int b) {
            double x = numKey(m_all[a], col), y = numKey(m_all[b], col);
            return asc ? x < y : x > y;
        });
    }
    resizeRows(m_view.size());
    touchAll();
}

QString ThreadModel::cellText(const ThreadRow &r, int col) const
{
    switch (col) {
    case TTid: return QString::number(r.tid);
    case TPid: return QString::number(r.pid);
    case TProc: return QString::fromLocal8Bit(r.procName);
    case TName: return QString::fromLocal8Bit(r.comm);
    case TState: return stateName(r.state);
    case TCpu: return r.cpu >= 0 ? QString::number(r.cpu) : QStringLiteral("-");
    case TPct: return QString::number(r.cpuPct, 'f', 1);
    case TNice: return QString::number(r.nice);
    case TPolicy: return policyName(r.policy);
    case TRt: return r.rtPrio ? QString::number(r.rtPrio) : QStringLiteral("-");
    case TUmin: return r.uclampMin >= 0 ? QString::number(r.uclampMin) : QStringLiteral("-");
    case TUmax: return r.uclampMax >= 0 ? QString::number(r.uclampMax) : QStringLiteral("-");
    case TVol: return QString::number(r.volRate, 'f', r.volRate < 100 ? 1 : 0);
    case TInvol: return QString::number(r.involRate, 'f', r.involRate < 100 ? 1 : 0);
    case TAff: return QString::fromLatin1(r.affinity);
    case TWchan: return r.wchan.isEmpty() ? QStringLiteral("-") : QString::fromLatin1(r.wchan);
    default: return {};
    }
}

QVariant ThreadModel::data(const QModelIndex &i, int role) const
{
    if (!i.isValid() || i.row() >= m_view.size())
        return {};
    const ThreadRow &r = m_all[m_view[i.row()]];
    const int c = i.column();
    switch (role) {
    case Qt::DisplayRole: return cellText(r, c);
    case AlignRole: return isTextCol(c) ? Qt::AlignLeft : Qt::AlignRight;
    case TintRole: return c == TState ? stateTint(r.state) : QString();
    case HeatRole: return c == TPct ? qBound(0.0, r.cpuPct / 100.0, 1.0) : 0.0;
    case TipRole:
        switch (c) {
        case TPct: return QStringLiteral("%1 ticks of CPU time").arg(r.ticks);
        case TState: return QStringLiteral("%1 (%2)").arg(QChar(r.state), stateName(r.state));
        case TVol:
        case TInvol: return QStringLiteral("%1 voluntary and %2 involuntary since the thread started").arg(r.vol).arg(r.invol);
        case TNice: return QStringLiteral("Kernel priority %1").arg(r.prio);
        case TProc: return QStringLiteral("PID %1, %2").arg(r.pid).arg(userName(r.uid));
        default: return QString();
        }
    case ChipRole: return false;
    case DepthRole: return 0;
    default: return {};
    }
}

// ---- ProcessModel

enum ProcCol { PName, PPid, PUser, PStatus, PCpu, PMem, PThreads, PCount };

ProcessModel::ProcessModel(QObject *parent) : BaseTable(parent)
{
    setHeaders({"Name", "PID", "User", "State", "CPU", "RSS", "Threads"}, PCpu, false);
    setKeyColumn(PPid);
    setHeaderTips({"Command name", "Process ID", "Owner of the process", "Scheduler state", "Sum of the CPU time of its threads, in percent of one vCPU",
                   "Resident set size", "Threads in the process"});
    const int w[PCount] = {26, 8, 12, 11, 8, 11, 9};
    for (int i = 0; i < PCount; ++i)
        m_chars[i] = w[i];
}

void ProcessModel::setThreads(const QVector<ThreadRow> &t)
{
    m_all = t;
    QHash<int, int> byPid;
    m_procs.clear();
    for (int i = 0; i < m_all.size(); ++i) {
        const ThreadRow &r = m_all[i];
        int pi;
        auto it = byPid.constFind(r.pid);
        if (it == byPid.constEnd()) {
            pi = m_procs.size();
            byPid.insert(r.pid, pi);
            Proc p;
            p.pid = r.pid;
            p.name = r.procName;
            p.uid = r.uid;
            p.state = r.state;
            p.rssKb = r.rssKb;
            m_procs.append(p);
        } else {
            pi = *it;
        }
        Proc &p = m_procs[pi];
        p.cpu += r.cpuPct;
        p.threads++;
        p.members.append(i);
        if (r.tid == r.pid) {
            p.state = r.state;
            p.uid = r.uid;
        }
    }
    for (Proc &p : m_procs) {
        for (int mi : std::as_const(p.members))
            if (m_all[mi].state == 'R') {
                p.state = 'R';
                break;
            }
    }
    QSet<int> live;
    for (const Proc &p : std::as_const(m_procs))
        live.insert(p.pid);
    m_open.intersect(live);
    resort();
}

void ProcessModel::resort()
{
    const int col = m_sortCol;
    const bool asc = m_asc;
    QVector<int> order(m_procs.size());
    for (int i = 0; i < order.size(); ++i)
        order[i] = i;
    std::stable_sort(order.begin(), order.end(), [&](int a, int b) {
        const Proc &x = m_procs[a], &y = m_procs[b];
        switch (col) {
        case PName: {
            int c = QString::compare(QString::fromLocal8Bit(x.name), QString::fromLocal8Bit(y.name), Qt::CaseInsensitive);
            return asc ? c < 0 : c > 0;
        }
        case PPid: return asc ? x.pid < y.pid : x.pid > y.pid;
        case PUser: {
            int c = QString::compare(userName(x.uid), userName(y.uid), Qt::CaseInsensitive);
            return asc ? c < 0 : c > 0;
        }
        case PStatus: return asc ? x.state < y.state : x.state > y.state;
        case PCpu: return asc ? x.cpu < y.cpu : x.cpu > y.cpu;
        case PMem: return asc ? x.rssKb < y.rssKb : x.rssKb > y.rssKb;
        case PThreads: return asc ? x.threads < y.threads : x.threads > y.threads;
        }
        return false;
    });
    m_view.clear();
    for (int pi : std::as_const(order)) {
        m_view.append({pi, -1});
        if (m_open.contains(m_procs[pi].pid)) {
            QVector<int> mem = m_procs[pi].members;
            std::stable_sort(mem.begin(), mem.end(), [&](int a, int b) { return m_all[a].cpuPct > m_all[b].cpuPct; });
            for (int mi : std::as_const(mem))
                m_view.append({pi, mi});
        }
    }
    resizeRows(m_view.size());
    touchAll();
}

void ProcessModel::toggle(int row)
{
    if (row < 0 || row >= m_view.size() || m_view[row].thread >= 0)
        return;
    int pid = m_procs[m_view[row].proc].pid;
    if (m_open.contains(pid))
        m_open.remove(pid);
    else
        m_open.insert(pid);
    resort();
}

QString ProcessModel::cellText(const Row &r, int col) const
{
    const Proc &p = m_procs[r.proc];
    if (r.thread < 0) {
        switch (col) {
        case PName: return QString::fromLocal8Bit(p.name);
        case PPid: return QString::number(p.pid);
        case PUser: return userName(p.uid);
        case PStatus: return stateName(p.state);
        case PCpu: return QString::number(p.cpu, 'f', 1) + QLatin1Char('%');
        case PMem: return Fmt::kb(double(p.rssKb));
        case PThreads: return QString::number(p.threads);
        }
        return {};
    }
    const ThreadRow &t = m_all[r.thread];
    switch (col) {
    case PName: return QString::fromLocal8Bit(t.comm);
    case PPid: return QString::number(t.tid);
    case PUser: return userName(t.uid);
    case PStatus: return stateName(t.state);
    case PCpu: return QString::number(t.cpuPct, 'f', 1) + QLatin1Char('%');
    default: return {};
    }
}

QVariant ProcessModel::data(const QModelIndex &i, int role) const
{
    if (!i.isValid() || i.row() >= m_view.size())
        return {};
    const Row &r = m_view[i.row()];
    const int c = i.column();
    const bool isProc = r.thread < 0;
    const Proc &p = m_procs[r.proc];
    switch (role) {
    case Qt::DisplayRole: return cellText(r, c);
    case AlignRole: return (c == PName || c == PUser || c == PStatus) ? Qt::AlignLeft : Qt::AlignRight;
    case TintRole: return c == PStatus ? stateTint(isProc ? p.state : m_all[r.thread].state) : QString();
    case HeatRole: {
        if (c == PCpu)
            return qBound(0.0, (isProc ? p.cpu : m_all[r.thread].cpuPct) / 100.0, 1.0);
        if (c == PMem && isProc)
            return qBound(0.0, double(p.rssKb) / 2000000.0, 1.0);
        return 0.0;
    }
    case TipRole:
        if (c == PMem && isProc)
            return QStringLiteral("%1 kB RSS").arg(p.rssKb);
        if (c == PName && isProc)
            return QStringLiteral("PID %1, %2 threads").arg(p.pid).arg(p.threads);
        return QString();
    case DepthRole: return isProc ? 0 : 1;
    case ExpandableRole: return isProc && p.threads > 1 && c == PName;
    case ExpandedRole: return isProc && m_open.contains(p.pid);
    case ChipRole: return false;
    default: return {};
    }
}

} // namespace ins

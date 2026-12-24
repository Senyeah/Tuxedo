// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include "sampler.h"

#include <QAbstractTableModel>
#include <QHash>
#include <QSet>
#include <QStringList>

namespace ins {

// Shared parts of the tables: headers, sort state, column width hints, and the roles the QML delegate reads.
// Updates keep the row positions, so a table keeps its scroll position while it refreshes.
class BaseTable : public QAbstractTableModel {
    Q_OBJECT
    Q_PROPERTY(int sortColumn READ sortColumn NOTIFY sortChanged)
    Q_PROPERTY(bool sortAscending READ sortAscending NOTIFY sortChanged)
    Q_PROPERTY(int hintVersion READ hintVersion NOTIFY hintsChanged)
    Q_PROPERTY(int count READ rowCount NOTIFY countChanged)
public:
    enum Roles { AlignRole = Qt::UserRole + 1, TintRole, HeatRole, TipRole, DepthRole, ExpandableRole, ExpandedRole, ChipRole };
    explicit BaseTable(QObject *parent = nullptr) : QAbstractTableModel(parent) {}
    int columnCount(const QModelIndex &p = {}) const override { return p.isValid() ? 0 : m_headers.size(); }
    QVariant headerData(int section, Qt::Orientation o, int role) const override;
    QHash<int, QByteArray> roleNames() const override;
    int sortColumn() const { return m_sortCol; }
    bool sortAscending() const { return m_asc; }
    int hintVersion() const { return m_hintVersion; }
    Q_INVOKABLE void sortBy(int col);
    Q_INVOKABLE void setSort(int col, bool asc);
    Q_INVOKABLE QStringList headers() const { return m_headers; }
    // One row for the detail sheet: {l, v, t, c} for each column, and a key that finds the row again after a sort
    Q_INVOKABLE QVariantList fields(int row) const;
    Q_INVOKABLE QString rowKey(int row) const;
    Q_INVOKABLE int rowForKey(const QString &key) const;
    void setKeyColumn(int col) { m_keyCol = col; }
    Q_INVOKABLE int hintChars(int col) const { return m_chars.value(col, 4); }
    Q_INVOKABLE QString headerTip(int col) const { return m_tips.value(col); }
    void setHeaderTips(const QStringList &t) { m_tips = t; }
    Q_INVOKABLE virtual void toggle(int row) { Q_UNUSED(row) }
    Q_INVOKABLE bool rightAligned(int col) const { return m_rows > 0 && data(index(0, col), AlignRole).toInt() == Qt::AlignRight; }

signals:
    void sortChanged();
    void hintsChanged();
    void countChanged();

protected:
    virtual void resort() = 0;
    void setHeaders(const QStringList &h, int defaultSortCol, bool asc);
    void noteChars(int col, int n);
    // Sets the row count without touching the other rows, then reports all data as changed.
    void resizeRows(int newCount);
    void touchAll();
    QStringList m_headers, m_tips;
    QVector<int> m_chars;
    int m_sortCol = 0;
    int m_keyCol = 0;
    bool m_asc = true;
    int m_rows = 0;
    int m_hintVersion = 0;
    int m_hintEmitted = 0;
};

struct Cell {
    QString text;
    QString tip;
    QString tint; // ok warn bad info dim, or empty
    double heat = 0;
    double sort = 0;
    bool right = false;
    bool chip = false;
};

class GridModel : public BaseTable {
    Q_OBJECT
public:
    explicit GridModel(QObject *parent = nullptr) : BaseTable(parent) {}
    void configure(const QStringList &headers, int sortCol, bool asc);
    void setRows(QVector<QVector<Cell>> rows);
    int rowCount(const QModelIndex &p = {}) const override { return p.isValid() ? 0 : m_rows; }
    QVariant data(const QModelIndex &i, int role) const override;

protected:
    void resort() override;

private:
    QVector<QVector<Cell>> m_data;
};

class ThreadModel : public BaseTable {
    Q_OBJECT
    Q_PROPERTY(QString filter READ filter WRITE setFilter NOTIFY filterChanged)
    Q_PROPERTY(int total READ total NOTIFY totalChanged)
public:
    explicit ThreadModel(QObject *parent = nullptr);
    void setThreads(const QVector<ThreadRow> &t);
    int rowCount(const QModelIndex &p = {}) const override { return p.isValid() ? 0 : m_rows; }
    QVariant data(const QModelIndex &i, int role) const override;
    QString filter() const { return m_filter; }
    void setFilter(const QString &f);
    int total() const { return m_all.size(); }

signals:
    void filterChanged();
    void totalChanged();

protected:
    void resort() override;

private:
    QString cellText(const ThreadRow &r, int col) const;
    QVector<ThreadRow> m_all;
    QVector<int> m_view;
    QString m_filter;
};

class ProcessModel : public BaseTable {
    Q_OBJECT
public:
    explicit ProcessModel(QObject *parent = nullptr);
    void setThreads(const QVector<ThreadRow> &t);
    int rowCount(const QModelIndex &p = {}) const override { return p.isValid() ? 0 : m_rows; }
    QVariant data(const QModelIndex &i, int role) const override;
    void toggle(int row) override;

protected:
    void resort() override;

private:
    struct Proc {
        int pid = 0;
        QByteArray name;
        quint32 uid = 0;
        char state = 'S';
        double cpu = 0;
        quint64 rssKb = 0;
        int threads = 0;
        QVector<int> members; // indexes into m_all
    };
    struct Row {
        int proc;
        int thread; // -1 for the process row
    };
    QString cellText(const Row &r, int col) const;
    QVector<ThreadRow> m_all;
    QVector<Proc> m_procs;
    QVector<Row> m_view;
    QSet<int> m_open;
};

QString userName(quint32 uid);
QString stateName(char s);

} // namespace ins

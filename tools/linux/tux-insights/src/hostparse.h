// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <QByteArray>
#include <QHash>
#include <QString>
#include <QVector>

namespace ins {

struct HostVcpu {
    int i = 0;
    QString kind, qos, state;
    int capacity = 0, el = -1;
    double hostMs = 0, wfi = 0, wfiMs = 0;
};

struct HostThread {
    qint64 tid = 0;
    QString name, state, qos;
    double cpuMs = 0;
    int pri = 0;
};

// One read of /.tux/insights. Object fields are flattened to "section.field" (see docs/insights.md).
struct HostData {
    bool valid = false;
    int version = 0;
    bool newer = false; // the host sends a format version this app does not know
    QHash<QString, double> n;
    QHash<QString, QString> s;
    QVector<HostVcpu> vcpus;
    QVector<HostThread> threads;
    QByteArray pretty;
    double wallMs = 0;
    bool reset = false;

    bool has(const QString &k) const { return n.contains(k); }
    double num(const QString &k, double d = 0) const { return n.value(k, d); }
    QString str(const QString &k) const { return s.value(k); }
};

HostData parseHost(const QByteArray &json);
// Indents JSON text and keeps the key order of the input.
QByteArray prettyJson(const QByteArray &json);

} // namespace ins

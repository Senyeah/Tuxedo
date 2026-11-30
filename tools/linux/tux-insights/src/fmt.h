// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <QObject>
#include <QString>
#include <QVariant>

namespace ins {

// Number formats for the UI. Metric prefixes (1000), exact values for tooltips.
class Fmt : public QObject {
    Q_OBJECT
public:
    using QObject::QObject;
    static QString pct(double v);
    static QString bytes(double b, int decimals = 1);
    static QString kb(double kb, int decimals = 1);
    static QString bytesPerSec(double b);
    static QString bitsPerSec(double bytesPerSec);
    static QString count(double v);
    static QString rate(double v, const QString &unit = QString());
    static QString ms(double ms);
    static QString duration(double secs);
    static QString raw(double v);
    static QString dec(double v, int decimals = 1);

    Q_INVOKABLE QString percent(const QVariant &v) const { return pct(v.toDouble()); }
    Q_INVOKABLE QString size(const QVariant &b, int decimals = 1) const { return bytes(b.toDouble(), decimals); }
    Q_INVOKABLE QString sizeKb(const QVariant &v, int decimals = 1) const { return kb(v.toDouble(), decimals); }
    Q_INVOKABLE QString speed(const QVariant &b) const { return bytesPerSec(b.toDouble()); }
    Q_INVOKABLE QString bps(const QVariant &bytesPerSec) const { return bitsPerSec(bytesPerSec.toDouble()); }
    Q_INVOKABLE QString num(const QVariant &v) const { return count(v.toDouble()); }
    Q_INVOKABLE QString perSec(const QVariant &v, const QString &unit = QString()) const { return rate(v.toDouble(), unit); }
    Q_INVOKABLE QString millis(const QVariant &v) const { return ms(v.toDouble()); }
    Q_INVOKABLE QString uptime(const QVariant &secs) const { return duration(secs.toDouble()); }
    Q_INVOKABLE QString exact(const QVariant &v) const { return raw(v.toDouble()); }
    Q_INVOKABLE QString fixed(const QVariant &v, int decimals = 1) const { return dec(v.toDouble(), decimals); }
    Q_INVOKABLE QString na() const { return QStringLiteral("Not available"); }
};

} // namespace ins

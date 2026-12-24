// SPDX-License-Identifier: GPL-2.0-or-later
#include "fmt.h"

#include <QLocale>
#include <cmath>

namespace ins {

static QString scaled(double v, const char *const *units, int n, int decimals)
{
    int i = 0;
    double a = std::fabs(v);
    while (i < n - 1 && a >= 999.95) {
        a /= 1000.0;
        v /= 1000.0;
        ++i;
    }
    return QString::number(v, 'f', i == 0 ? 0 : decimals) + QLatin1Char(' ') + QLatin1String(units[i]);
}

QString Fmt::pct(double v)
{
    if (!std::isfinite(v))
        return QStringLiteral("-");
    return QString::number(v, 'f', v < 10 && v > 0 ? 1 : 0) + QLatin1Char('%');
}

QString Fmt::bytes(double b, int decimals)
{
    static const char *const u[] = {"B", "kB", "MB", "GB", "TB"};
    return scaled(b, u, 5, decimals);
}

QString Fmt::kb(double v, int decimals)
{
    return bytes(v * 1000.0 * 1.024, decimals);
}

QString Fmt::bytesPerSec(double b)
{
    static const char *const u[] = {"B/s", "kB/s", "MB/s", "GB/s"};
    return scaled(b, u, 4, 1);
}

QString Fmt::bitsPerSec(double bytesPerSec)
{
    static const char *const u[] = {"bps", "kbps", "Mbps", "Gbps"};
    return scaled(bytesPerSec * 8.0, u, 4, 1);
}

QString Fmt::count(double v)
{
    return QLocale(QLocale::English).toString(qlonglong(std::llround(v)));
}

QString Fmt::rate(double v, const QString &unit)
{
    QString s;
    if (v >= 1e6)
        s = QString::number(v / 1e6, 'f', v >= 1e7 ? 0 : 1) + QLatin1String(" M");
    else if (v >= 100000)
        s = QString::number(v / 1000.0, 'f', 0) + QLatin1String(" k");
    else if (v >= 1000)
        s = QString::number(v / 1000.0, 'f', 1) + QLatin1String(" k");
    else
        s = QString::number(v, 'f', v < 10 && v > 0 ? 1 : 0) + QLatin1Char(' ');
    return s + (unit.isEmpty() ? QStringLiteral("/s") : unit);
}

QString Fmt::ms(double v)
{
    if (v >= 1000)
        return QString::number(v / 1000.0, 'f', 2) + QLatin1String(" s");
    return QString::number(v, 'f', v < 10 ? 2 : v < 100 ? 1 : 0) + QLatin1String(" ms");
}

QString Fmt::duration(double secs)
{
    qint64 t = qint64(secs);
    const QString days = t >= 86400 ? QStringLiteral("%1 d ").arg(t / 86400) : QString();
    return days + QStringLiteral("%1:%2:%3")
        .arg((t / 3600) % 24, 2, 10, QLatin1Char('0'))
        .arg((t / 60) % 60, 2, 10, QLatin1Char('0'))
        .arg(t % 60, 2, 10, QLatin1Char('0'));
}

QString Fmt::raw(double v)
{
    if (v == std::floor(v) && std::fabs(v) < 1e15)
        return QLocale(QLocale::English).toString(qlonglong(v));
    return QString::number(v, 'f', 4);
}

QString Fmt::dec(double v, int decimals)
{
    return QString::number(v, 'f', decimals);
}

} // namespace ins

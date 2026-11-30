// SPDX-License-Identifier: GPL-2.0-or-later
#include "graph.h"

#include <QPainter>
#include <QPainterPath>
#include <cmath>

namespace ins {

void SeriesBuf::push(double t, double v)
{
    m_pts.append({t, v});
    while (m_pts.size() > 2 && t - m_pts.first().t > kWindow + 1.0)
        m_pts.removeFirst();
    emit changed();
}

GraphItem::GraphItem(QQuickItem *parent) : QQuickPaintedItem(parent)
{
    setAntialiasing(true);
    connect(this, &GraphItem::styleChanged, this, &GraphItem::refresh);
}

void GraphItem::setSeries(QObject *s)
{
    auto *b = qobject_cast<SeriesBuf *>(s);
    if (b == m_s1)
        return;
    if (m_s1)
        disconnect(m_s1, nullptr, this, nullptr);
    m_s1 = b;
    if (b)
        connect(b, &SeriesBuf::changed, this, &GraphItem::refresh);
    emit seriesChanged();
    refresh();
}

void GraphItem::setSeries2(QObject *s)
{
    auto *b = qobject_cast<SeriesBuf *>(s);
    if (b == m_s2)
        return;
    if (m_s2)
        disconnect(m_s2, nullptr, this, nullptr);
    m_s2 = b;
    if (b)
        connect(b, &SeriesBuf::changed, this, &GraphItem::refresh);
    emit seriesChanged();
    refresh();
}

static double niceCeil(double v)
{
    if (v <= 0)
        return 1;
    double e = std::pow(10.0, std::floor(std::log10(v)));
    double m = v / e;
    double n = m <= 1 ? 1 : m <= 2 ? 2 : m <= 5 ? 5 : 10;
    return n * e;
}

void GraphItem::drawSeries(QPainter *p, SeriesBuf *s, const QColor &c, double tNew, double top)
{
    const auto &pts = s->points();
    if (pts.isEmpty())
        return;
    const double w = width() - 1, h = height() - 1;
    auto X = [&](double t) { return w * (1.0 - (tNew - t) / SeriesBuf::kWindow); };
    auto Y = [&](double v) { return h - qBound(0.0, v / top, 1.0) * (h - 1.0); };
    QPainterPath line;
    line.moveTo(X(pts.first().t), Y(pts.first().v));
    for (int i = 1; i < pts.size(); ++i)
        line.lineTo(X(pts[i].t), Y(pts[i].v));
    if (m_fill) {
        QPainterPath area = line;
        area.lineTo(X(pts.last().t), h);
        area.lineTo(X(pts.first().t), h);
        area.closeSubpath();
        QColor f = c;
        f.setAlphaF(0.22);
        p->fillPath(area, f);
    }
    p->setPen(QPen(c, 1.5, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
    p->drawPath(line);
}

double GraphItem::scaleTop() const
{
    if (m_max > 0)
        return m_max;
    double mx = 0;
    for (SeriesBuf *s : {m_s1.data(), m_s2.data()}) {
        if (!s)
            continue;
        for (const auto &pt : s->points())
            mx = qMax(mx, pt.v);
    }
    return niceCeil(mx * 1.05);
}

void GraphItem::refresh()
{
    double t = scaleTop();
    if (!qFuzzyCompare(t + 1, m_shown + 1)) {
        m_shown = t;
        emit scaleChanged();
    }
    update();
}

void GraphItem::paint(QPainter *p)
{
    const double w = width(), h = height();
    if (w < 4 || h < 4)
        return;
    if (m_gridOn) {
        p->setPen(QPen(m_grid, 1));
        const int vx = qMax(2, int(w / 40));
        for (int i = 1; i < vx; ++i) {
            double x = std::round(w * i / vx) + 0.5;
            p->drawLine(QPointF(x, 0), QPointF(x, h));
        }
        for (int i = 1; i < 4; ++i) {
            double y = std::round(h * i / 4) + 0.5;
            p->drawLine(QPointF(0, y), QPointF(w, y));
        }
    }
    double tNew = 0;
    if (m_s1 && !m_s1->points().isEmpty())
        tNew = m_s1->points().last().t;
    if (m_s2 && !m_s2->points().isEmpty())
        tNew = qMax(tNew, m_s2->points().last().t);
    const double top = scaleTop();
    if (m_s2)
        drawSeries(p, m_s2, m_color2, tNew, top);
    if (m_s1)
        drawSeries(p, m_s1, m_color, tNew, top);
    if (m_borderOn) {
        p->setPen(QPen(m_border, 1));
        p->setBrush(Qt::NoBrush);
        p->drawRect(QRectF(0.5, 0.5, w - 1, h - 1));
    }
}

} // namespace ins

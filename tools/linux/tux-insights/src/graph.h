// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <QColor>
#include <QObject>
#include <QPointer>
#include <QQuickPaintedItem>
#include <QVector>

namespace ins {

// The last 60 s of one value.
class SeriesBuf : public QObject {
    Q_OBJECT
    Q_PROPERTY(double last READ last NOTIFY changed)
    Q_PROPERTY(int count READ count NOTIFY changed)
public:
    struct Pt {
        double t, v;
    };
    explicit SeriesBuf(QObject *parent = nullptr) : QObject(parent) {}
    void push(double t, double v);
    double last() const { return m_pts.isEmpty() ? 0 : m_pts.last().v; }
    int count() const { return m_pts.size(); }
    const QVector<Pt> &points() const { return m_pts; }
    static constexpr double kWindow = 60.0;

signals:
    void changed();

private:
    QVector<Pt> m_pts;
};

class GraphItem : public QQuickPaintedItem {
    Q_OBJECT
    Q_PROPERTY(QObject *series READ series WRITE setSeries NOTIFY seriesChanged)
    Q_PROPERTY(QObject *series2 READ series2 WRITE setSeries2 NOTIFY seriesChanged)
    Q_PROPERTY(QColor color MEMBER m_color NOTIFY styleChanged)
    Q_PROPERTY(QColor color2 MEMBER m_color2 NOTIFY styleChanged)
    Q_PROPERTY(QColor gridColor MEMBER m_grid NOTIFY styleChanged)
    Q_PROPERTY(QColor borderColor MEMBER m_border NOTIFY styleChanged)
    Q_PROPERTY(double maxValue MEMBER m_max NOTIFY styleChanged)
    Q_PROPERTY(bool fill MEMBER m_fill NOTIFY styleChanged)
    Q_PROPERTY(bool grid MEMBER m_gridOn NOTIFY styleChanged)
    Q_PROPERTY(bool border MEMBER m_borderOn NOTIFY styleChanged)
    Q_PROPERTY(double shownMax READ shownMax NOTIFY scaleChanged)
public:
    explicit GraphItem(QQuickItem *parent = nullptr);
    void paint(QPainter *p) override;
    QObject *series() const { return m_s1; }
    QObject *series2() const { return m_s2; }
    void setSeries(QObject *s);
    void setSeries2(QObject *s);
    double shownMax() const { return m_shown; }

signals:
    void seriesChanged();
    void styleChanged();
    void scaleChanged();

private:
    double scaleTop() const;
    void refresh();
    void drawSeries(QPainter *p, SeriesBuf *s, const QColor &c, double tNew, double top);
    QPointer<SeriesBuf> m_s1, m_s2;
    QColor m_color{0, 120, 215}, m_color2{200, 100, 30}, m_grid{128, 128, 128, 60}, m_border{128, 128, 128, 160};
    double m_max = 0;
    bool m_fill = true, m_gridOn = true, m_borderOn = true;
    double m_shown = 0;
};

} // namespace ins

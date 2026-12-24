// SPDX-License-Identifier: GPL-2.0-or-later
#include "controller.h"
#include "fmt.h"
#include "graph.h"

#include <QApplication>
#include <QCommandLineParser>
#include <QFileInfo>
#include <QIcon>
#include <QLibraryInfo>
#include <QPalette>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QtQml>
#include <QQuickStyle>
#include <QQuickWindow>
#include <QTimer>

static QPalette breezePalette(bool dark)
{
    auto c = [](const char *h) { return QColor(QLatin1String(h)); };
    QPalette p;
    if (dark) {
        p.setColor(QPalette::Window, c("#31363b"));
        p.setColor(QPalette::WindowText, c("#eff0f1"));
        p.setColor(QPalette::Base, c("#232629"));
        p.setColor(QPalette::AlternateBase, c("#31363b"));
        p.setColor(QPalette::Text, c("#eff0f1"));
        p.setColor(QPalette::Button, c("#31363b"));
        p.setColor(QPalette::ButtonText, c("#eff0f1"));
        p.setColor(QPalette::Highlight, c("#3daee9"));
        p.setColor(QPalette::HighlightedText, c("#eff0f1"));
        p.setColor(QPalette::Link, c("#1d99f3"));
        p.setColor(QPalette::ToolTipBase, c("#31363b"));
        p.setColor(QPalette::ToolTipText, c("#eff0f1"));
        p.setColor(QPalette::PlaceholderText, c("#7f8c8d"));
        p.setColor(QPalette::Disabled, QPalette::Text, c("#7f8c8d"));
        p.setColor(QPalette::Disabled, QPalette::WindowText, c("#7f8c8d"));
        p.setColor(QPalette::Light, c("#4d5359"));
        p.setColor(QPalette::Mid, c("#3b4045"));
        p.setColor(QPalette::Dark, c("#1b1e20"));
    } else {
        p.setColor(QPalette::Window, c("#eff0f1"));
        p.setColor(QPalette::WindowText, c("#232627"));
        p.setColor(QPalette::Base, c("#fcfcfc"));
        p.setColor(QPalette::AlternateBase, c("#eff0f1"));
        p.setColor(QPalette::Text, c("#232627"));
        p.setColor(QPalette::Button, c("#eff0f1"));
        p.setColor(QPalette::ButtonText, c("#232627"));
        p.setColor(QPalette::Highlight, c("#3daee9"));
        p.setColor(QPalette::HighlightedText, c("#fcfcfc"));
        p.setColor(QPalette::Link, c("#2980b9"));
        p.setColor(QPalette::ToolTipBase, c("#232627"));
        p.setColor(QPalette::ToolTipText, c("#eff0f1"));
        p.setColor(QPalette::PlaceholderText, c("#7f8c8d"));
        p.setColor(QPalette::Disabled, QPalette::Text, c("#a1a9b1"));
        p.setColor(QPalette::Disabled, QPalette::WindowText, c("#a1a9b1"));
        p.setColor(QPalette::Light, c("#ffffff"));
        p.setColor(QPalette::Mid, c("#bcc0c4"));
        p.setColor(QPalette::Dark, c("#8e9399"));
    }
    return p;
}

int main(int argc, char **argv)
{
    QApplication app(argc, argv);
    app.setApplicationName("tux-insights");
    app.setApplicationDisplayName("Tuxedo Insights");
    app.setApplicationVersion("1.1.0");
    app.setDesktopFileName("tux-insights");
    app.setWindowIcon(QIcon::fromTheme("tux-insights"));

    QCommandLineParser cli;
    cli.setApplicationDescription("Low-level view of a Tuxedo machine");
    cli.addHelpOption();
    cli.addVersionOption();
    QCommandLineOption shot("screenshot", "Save the window to a PNG file and quit.", "file");
    QCommandLineOption tab("tab", "Tab to show, from 0.", "n", "0");
    QCommandLineOption page("page", "Task Manager page: performance, processes or details.", "name", "performance");
    QCommandLineOption res("resource", "Performance resource: cpu, memory, disk, network, gpu, vdec, venc.", "name", "cpu");
    QCommandLineOption after("after", "Seconds to wait before the screenshot.", "seconds", "4");
    QCommandLineOption scheme("scheme", "Colour scheme: light or dark.", "name");
    QCommandLineOption detail("detail", "Turn on the detailed engine counters.");
    QCommandLineOption logical("logical", "Show the graph of each vCPU on the CPU page.");
    QCommandLineOption size("size", "Window size.", "WxH", "1280x800");
    cli.addOptions({shot, tab, page, res, after, scheme, detail, logical, size});
    cli.process(app);

    QString sch = cli.value(scheme);
    if (sch.isEmpty())
        sch = qEnvironmentVariable("TUX_INSIGHTS_SCHEME");
    if (!sch.isEmpty())
        app.setPalette(breezePalette(sch == "dark"));

    if (QFileInfo::exists(QLibraryInfo::path(QLibraryInfo::QmlImportsPath) + "/org/kde/desktop/qmldir"))
        QQuickStyle::setStyle("org.kde.desktop");
    else
        QQuickStyle::setStyle("Fusion");

    ins::FsRoot fs(qEnvironmentVariable("TUX_INSIGHTS_ROOT"));
    ins::Controller ctl(fs, qEnvironmentVariable("TUX_INSIGHTS_HOST"));
    ins::Fmt fmt;
    if (cli.isSet(detail))
        ctl.setDetail(true);

    qmlRegisterType<ins::GraphItem>("TuxInsightsItems", 1, 0, "Graph");
    QQmlApplicationEngine engine;
    QQmlContext *ctx = engine.rootContext();
    ctx->setContextProperty("ins", &ctl);
    ctx->setContextProperty("m", ctl.metrics());
    ctx->setContextProperty("fmt", &fmt);
    ctx->setContextProperty("startTab", cli.value(tab).toInt());
    ctx->setContextProperty("startPage", cli.value(page));
    ctx->setContextProperty("startResource", cli.value(res));
    ctx->setContextProperty("startLogical", cli.isSet(logical));
    ctx->setContextProperty("startMaximized", !cli.isSet(shot));
    // The module is in the executable, under qrc:/TuxInsights
    engine.addImportPath(QStringLiteral("qrc:/"));
    engine.loadFromModule("TuxInsights", "Main");
    if (engine.rootObjects().isEmpty())
        return 1;

    auto *win = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
    if (!win)
        return 1;
    QObject::connect(win, &QWindow::visibilityChanged, &ctl, [&ctl](QWindow::Visibility v) {
        ctl.setHidden(v == QWindow::Minimized || v == QWindow::Hidden);
    });

    if (cli.isSet(shot)) {
        const QStringList wh = cli.value(size).split('x');
        if (wh.size() == 2)
            win->resize(wh[0].toInt(), wh[1].toInt());
        const QString file = cli.value(shot);
        QTimer::singleShot(int(cli.value(after).toDouble() * 1000), &app, [&app, win, file] {
            QImage img = win->grabWindow();
            const bool ok = img.save(file);
            if (!ok)
                qWarning("Cannot write %s", qPrintable(file));
            app.exit(ok ? 0 : 1);
        });
    }
    return app.exec();
}

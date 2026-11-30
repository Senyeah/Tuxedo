// SPDX-License-Identifier: GPL-2.0-or-later
// Tests for the host page parser (docs/insights.md) and the JSON indenter.
#include "hostparse.h"

#include <QFile>
#include <QtTest>

using namespace ins;

class TstHost : public QObject {
    Q_OBJECT
    static QByteArray fx(int n)
    {
        QFile f(QStringLiteral(FIXTURES "/replay-host/%1.json").arg(n));
        return f.open(QIODevice::ReadOnly) ? f.readAll() : QByteArray();
    }

private slots:
    void fixture()
    {
        HostData h = parseHost(fx(0));
        QVERIFY(h.valid);
        QCOMPARE(h.version, 1);
        QCOMPARE(h.str("host.model"), QString("iPhone19,2"));
        QCOMPARE(h.str("host.os"), QString("27.3"));
        QCOMPARE(h.num("host.pcores"), 2.0);
        QCOMPARE(h.num("uptime_ms"), 734512.0);
        QCOMPARE(h.num("engine.blocks_run"), 9123412345.0 + 0);
        QCOMPARE(h.num("engine.dispatch.miss") > 0, true);
        QCOMPARE(h.str("gpu.renderer"), QString("Apple A20 GPU"));
        QCOMPARE(h.num("gpu.accel"), 1.0);
        QCOMPARE(h.num("detail"), 1.0);
        QVERIFY(h.has("disk.flushes"));
        QVERIFY(h.has("net.dns_unanswered"));
        QVERIFY(!h.has("host.threads"));
    }
    void vcpusAndThreads()
    {
        HostData h = parseHost(fx(1));
        QCOMPARE(h.vcpus.size(), 6);
        QCOMPARE(h.vcpus[0].kind, QString("big"));
        QCOMPARE(h.vcpus[0].capacity, 1024);
        QCOMPARE(h.vcpus[5].kind, QString("small"));
        QCOMPARE(h.vcpus[4].state, QString("off"));
        QVERIFY(h.vcpus[0].hostMs > 0);
        QVERIFY(h.vcpus[1].wfi > 0);
        QVERIFY(h.threads.size() >= 10);
        QCOMPARE(h.threads[0].name, QString("tux-cpu0"));
        QCOMPARE(h.threads[0].qos, QString("ui"));
        QVERIFY(h.threads[0].cpuMs > 0);
        QVERIFY(h.threads[0].tid > 0);
    }
    void countersRise()
    {
        HostData a = parseHost(fx(0)), b = parseHost(fx(1));
        QVERIFY(b.num("engine.blocks_run") > a.num("engine.blocks_run"));
        QVERIFY(b.num("uptime_ms") > a.num("uptime_ms"));
    }
    void example()
    {
        // the example of docs/insights.md, cut down
        const QByteArray j = QByteArray("{'v':1,'uptime_ms':5,'detail':false,'host':{'model':'X','thermal':-1,'low_power':0,"
                                        "'threads':[{'tid':1,'name':'a','cpu_ms':3,'state':'running','qos':'ui','pri':47}]},"
                                        "'vcpus':[{'i':2,'kind':'small','capacity':384,'qos':'utility','state':'idle','el':1,"
                                        "'host_ms':9,'wfi':1,'wfi_ms':2}],"
                                        "'gpu':{'accel':false,'frames':10},'future':{'field':1.5}}")
                                 .replace('\'', '"');
        HostData h = parseHost(j);
        QVERIFY(h.valid);
        QCOMPARE(h.num("host.thermal"), -1.0);
        QCOMPARE(h.num("gpu.accel"), 0.0);
        QCOMPARE(h.num("gpu.frames"), 10.0);
        QCOMPARE(h.num("future.field"), 1.5);
        QCOMPARE(h.threads.size(), 1);
        QCOMPARE(h.vcpus[0].i, 2);
        QCOMPARE(h.vcpus[0].el, 1);
        // a field the host leaves out is simply not there
        QVERIFY(!h.has("host.avail_mb"));
        QCOMPARE(h.num("host.avail_mb", -1), -1.0);
    }
    void bad()
    {
        QVERIFY(!parseHost("").valid);
        QVERIFY(!parseHost("not json").valid);
        QVERIFY(!parseHost("[1,2]").valid);
        QVERIFY(!parseHost("{\"uptime_ms\":1}").valid);
        QVERIFY(!parseHost("{\"v\":0}").valid);
        QVERIFY(!parseHost("{\"v\":1,").valid);
        // an HTML error page from some other server
        QVERIFY(!parseHost("<html><body>404</body></html>").valid);
    }
    void versions()
    {
        HostData one = parseHost("{\"v\":1,\"uptime_ms\":1}");
        QVERIFY(one.valid);
        QVERIFY(!one.newer);
        HostData two = parseHost("{\"v\":2,\"uptime_ms\":1}");
        QVERIFY(!two.valid);
        QVERIFY(two.newer);
        HostData zero = parseHost("{\"v\":0}");
        QVERIFY(!zero.valid);
        QVERIFY(!zero.newer);
    }
    void pretty()
    {
        const QByteArray out = prettyJson("{\"b\":1,\"a\":{\"x\":[1,2],\"e\":{},\"s\":\"q,{:\\\"}\"}}");
        QCOMPARE(out, QByteArray("{\n  \"b\": 1,\n  \"a\": {\n    \"x\": [\n      1,\n      2\n    ],\n    \"e\": {},\n"
                                 "    \"s\": \"q,{:\\\"}\"\n  }\n}\n"));
        // the key order of the input stays
        HostData h = parseHost(fx(2));
        QVERIFY(h.pretty.indexOf("\"v\"") < h.pretty.indexOf("\"host\""));
    }
};

QTEST_APPLESS_MAIN(TstHost)
#include "tst_host.moc"

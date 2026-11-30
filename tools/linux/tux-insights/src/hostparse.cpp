// SPDX-License-Identifier: GPL-2.0-or-later
#include "hostparse.h"

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>

namespace ins {

static void flatten(const QJsonObject &o, const QString &prefix, HostData &d)
{
    for (auto it = o.begin(); it != o.end(); ++it) {
        QString key = prefix.isEmpty() ? it.key() : prefix + "." + it.key();
        const QJsonValue &v = it.value();
        if (v.isObject())
            flatten(v.toObject(), key, d);
        else if (v.isBool())
            d.n.insert(key, v.toBool() ? 1 : 0);
        else if (v.isDouble())
            d.n.insert(key, v.toDouble());
        else if (v.isString())
            d.s.insert(key, v.toString());
    }
}

QByteArray prettyJson(const QByteArray &json)
{
    QByteArray out;
    int depth = 0;
    bool inStr = false, esc = false;
    auto nl = [&] {
        out += '\n';
        out += QByteArray(depth * 2, ' ');
    };
    for (int i = 0; i < json.size(); ++i) {
        const char c = json[i];
        if (inStr) {
            out += c;
            if (esc)
                esc = false;
            else if (c == '\\')
                esc = true;
            else if (c == '"')
                inStr = false;
            continue;
        }
        switch (c) {
        case '"':
            inStr = true;
            out += c;
            break;
        case '{':
        case '[': {
            int j = i + 1;
            while (j < json.size() && (json[j] == ' ' || json[j] == '\n' || json[j] == '\t' || json[j] == '\r'))
                ++j;
            out += c;
            if (j < json.size() && (json[j] == '}' || json[j] == ']')) {
                out += json[j];
                i = j;
            } else {
                ++depth;
                nl();
            }
            break;
        }
        case '}':
        case ']':
            --depth;
            nl();
            out += c;
            break;
        case ',':
            out += c;
            nl();
            break;
        case ':':
            out += ": ";
            break;
        case ' ':
        case '\n':
        case '\t':
        case '\r':
            break;
        default:
            out += c;
        }
    }
    out += '\n';
    return out;
}

HostData parseHost(const QByteArray &json)
{
    HostData d;
    QJsonParseError err;
    QJsonDocument doc = QJsonDocument::fromJson(json, &err);
    if (err.error != QJsonParseError::NoError || !doc.isObject())
        return d;
    QJsonObject root = doc.object();
    d.version = root.value("v").toInt(0);
    if (d.version != 1) {
        d.newer = d.version > 1;
        return d;
    }
    d.valid = true;
    d.pretty = prettyJson(json);

    QJsonObject flat = root;
    QJsonObject host = root.value("host").toObject();
    for (const QJsonValue &tv : host.value("threads").toArray()) {
        QJsonObject t = tv.toObject();
        HostThread th;
        th.tid = qint64(t.value("tid").toDouble());
        th.name = t.value("name").toString();
        th.state = t.value("state").toString();
        th.qos = t.value("qos").toString();
        th.cpuMs = t.value("cpu_ms").toDouble();
        th.pri = t.value("pri").toInt();
        d.threads.append(th);
    }
    host.remove("threads");
    flat.insert("host", host);
    for (const QJsonValue &vv : root.value("vcpus").toArray()) {
        QJsonObject v = vv.toObject();
        HostVcpu c;
        c.i = v.value("i").toInt();
        c.kind = v.value("kind").toString();
        c.qos = v.value("qos").toString();
        c.state = v.value("state").toString();
        c.capacity = v.value("capacity").toInt();
        c.el = v.contains("el") ? v.value("el").toInt() : -1;
        c.hostMs = v.value("host_ms").toDouble();
        c.wfi = v.value("wfi").toDouble();
        c.wfiMs = v.value("wfi_ms").toDouble();
        d.vcpus.append(c);
    }
    flat.remove("vcpus");
    flatten(flat, QString(), d);
    return d;
}

} // namespace ins

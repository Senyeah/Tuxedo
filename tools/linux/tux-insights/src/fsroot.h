// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <QByteArray>
#include <QString>
#include <QStringList>
#include <QVector>
#include <string>

namespace ins {

// Reads /proc and /sys, or a replay tree: root/proc, root/sys (root/N/... for numbered snapshots).
class FsRoot {
public:
    FsRoot() = default;
    explicit FsRoot(const QString &root);
    bool replay() const { return !m_root.empty(); }
    // True when the numbered snapshots start again
    bool advance();
    int readFile(const char *path, char *buf, int cap) const;
    QByteArray read(const char *path, int max = 1 << 20) const;
    QVector<int> numericDirs(const char *path) const;
    QStringList listDir(const char *path) const;
    QByteArray readLink(const char *path) const;
    bool exists(const char *path) const;
    // The real path of a file under this root if it stays inside /proc or /sys, else "".
    QString resolve(const QString &path) const;

private:
    void rebase();
    std::string m_root;
    std::string m_base;
    int m_count = 0;
    int m_index = 0;
};

} // namespace ins

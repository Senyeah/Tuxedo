// SPDX-License-Identifier: GPL-2.0-or-later
#include "fsroot.h"

#include <QDir>
#include <QFileInfo>
#include <cerrno>
#include <cstdio>
#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace ins {

FsRoot::FsRoot(const QString &root) : m_root(root.toStdString())
{
    while (!m_root.empty() && m_root.back() == '/')
        m_root.pop_back();
    if (m_root.empty())
        return;
    while (QFileInfo(QString::fromStdString(m_root) + "/" + QString::number(m_count)).isDir())
        ++m_count;
    rebase();
}

void FsRoot::rebase()
{
    m_base = m_count > 0 ? m_root + "/" + std::to_string(m_index % m_count) : m_root;
}

bool FsRoot::advance()
{
    if (m_count <= 0)
        return false;
    ++m_index;
    rebase();
    return m_index % m_count == 0;
}

static bool fullPath(const std::string &base, const char *path, char *out, size_t n)
{
    int r = snprintf(out, n, "%s%s", base.c_str(), path);
    return r > 0 && size_t(r) < n;
}

int FsRoot::readFile(const char *path, char *buf, int cap) const
{
    char full[512];
    if (!fullPath(m_base, path, full, sizeof full))
        return -1;
    int fd = ::open(full, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0)
        return -1;
    int total = 0;
    while (total < cap) {
        ssize_t r = ::read(fd, buf + total, size_t(cap - total));
        if (r < 0) {
            if (errno == EINTR)
                continue;
            if (total == 0)
                total = -1;
            break;
        }
        if (r == 0)
            break;
        total += int(r);
    }
    ::close(fd);
    return total;
}

QByteArray FsRoot::read(const char *path, int max) const
{
    char full[512];
    QByteArray out;
    if (!fullPath(m_base, path, full, sizeof full))
        return out;
    int fd = ::open(full, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0)
        return out;
    char chunk[16384];
    while (out.size() < max) {
        ssize_t r = ::read(fd, chunk, sizeof chunk);
        if (r < 0 && errno == EINTR)
            continue;
        if (r <= 0)
            break;
        out.append(chunk, int(r));
    }
    ::close(fd);
    return out;
}

QVector<int> FsRoot::numericDirs(const char *path) const
{
    QVector<int> out;
    char full[512];
    if (!fullPath(m_base, path, full, sizeof full))
        return out;
    DIR *d = ::opendir(full);
    if (!d)
        return out;
    while (dirent *e = ::readdir(d)) {
        const char *n = e->d_name;
        if (*n < '0' || *n > '9')
            continue;
        int v = 0;
        for (; *n >= '0' && *n <= '9'; ++n)
            v = v * 10 + (*n - '0');
        if (!*n)
            out.append(v);
    }
    ::closedir(d);
    return out;
}

QStringList FsRoot::listDir(const char *path) const
{
    QStringList out;
    char full[512];
    if (!fullPath(m_base, path, full, sizeof full))
        return out;
    DIR *d = ::opendir(full);
    if (!d)
        return out;
    while (dirent *e = ::readdir(d)) {
        if (e->d_name[0] != '.')
            out << QString::fromLocal8Bit(e->d_name);
    }
    ::closedir(d);
    out.sort();
    return out;
}

QByteArray FsRoot::readLink(const char *path) const
{
    char full[512], tgt[512];
    if (!fullPath(m_base, path, full, sizeof full))
        return {};
    ssize_t r = ::readlink(full, tgt, sizeof tgt);
    return r > 0 ? QByteArray(tgt, int(r)) : QByteArray();
}

bool FsRoot::exists(const char *path) const
{
    char full[512];
    struct stat st;
    return fullPath(m_base, path, full, sizeof full) && ::stat(full, &st) == 0;
}

} // namespace ins

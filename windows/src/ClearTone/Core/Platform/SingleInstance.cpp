#include "Core/Platform/SingleInstance.h"

#include "Core/Logging/CTLog.h"

#include <QCryptographicHash>
#include <QDir>
#include <QLocalSocket>

#ifdef Q_OS_WIN
#include <windows.h>
#endif

namespace ct {

SingleInstance::SingleInstance(const QString& storageRoot)
    : m_serverName(QStringLiteral("cleartone-")
          + QString::fromLatin1(QCryptographicHash::hash(
                QDir(storageRoot).absolutePath().toUtf8(), QCryptographicHash::Sha256)
                                    .toHex()
                                    .left(16)))
    , m_lock(QDir(storageRoot).filePath(QStringLiteral(".instance.lock")))
{
    QDir().mkpath(storageRoot);
    // 不按时间判定过期；持有者进程已不在时 QLockFile 仍会自动清理
    m_lock.setStaleLockTime(0);
}

bool SingleInstance::acquire(int waitMs)
{
    if (!m_lock.tryLock(0)) {
        if (m_lock.error() == QLockFile::LockFailedError) {
            if (notifyRunningInstance()) return false;
            // 已有实例没应答：多半正在退出或刚启动，稍等再试
            if (!m_lock.tryLock(waitMs) && m_lock.error() == QLockFile::LockFailedError) {
                notifyRunningInstance();
                return false;
            }
        } else {
            // 锁文件本身建不了（目录权限异常等），不因此拒绝启动
            CTLog::general().warn(QStringLiteral("无法创建单实例锁文件，跳过检查"));
            return true;
        }
    }

    QLocalServer::removeServer(m_serverName);
    m_server = std::make_unique<QLocalServer>();
    m_server->setSocketOptions(QLocalServer::UserAccessOption);
    QObject::connect(m_server.get(), &QLocalServer::newConnection, m_server.get(), [this] {
        while (QLocalSocket* socket = m_server->nextPendingConnection()) {
            QObject::connect(socket, &QLocalSocket::disconnected, socket, &QObject::deleteLater);
            socket->write("ok");
            socket->flush();
            if (onActivateRequested) onActivateRequested();
        }
    });
    if (!m_server->listen(m_serverName)) {
        CTLog::general().warn(QStringLiteral("单实例通道监听失败：%1").arg(m_server->errorString()));
    }
    return true;
}

bool SingleInstance::notifyRunningInstance() const
{
#ifdef Q_OS_WIN
    // 前台权限在用户刚启动的这个进程手里，让出去对方才能把窗口提到最前
    AllowSetForegroundWindow(ASFW_ANY);
#endif
    QLocalSocket socket;
    socket.connectToServer(m_serverName);
    if (!socket.waitForConnected(500)) return false;
    return socket.waitForReadyRead(1000);
}

} // namespace ct

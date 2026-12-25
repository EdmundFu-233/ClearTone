#pragma once

#include <QLocalServer>
#include <QLockFile>
#include <QString>

#include <functional>
#include <memory>

namespace ct {

/// 同一份数据目录只允许一个进程：两个进程各写各的设置与队列会互相覆盖。
/// 独占靠锁文件（Windows 的命名管道允许多个进程同时监听同名管道，不能当锁用），
/// 本地 socket 只用来通知已有进程把窗口显示出来。
class SingleInstance {
public:
    explicit SingleInstance(const QString& storageRoot);

    /// true 表示本进程可以继续启动；false 表示已有实例在运行，且已请它显示窗口。
    bool acquire(int waitMs = 3000);

    std::function<void()> onActivateRequested;

private:
    bool notifyRunningInstance() const;

    QString m_serverName;
    QLockFile m_lock;
    std::unique_ptr<QLocalServer> m_server;
};

} // namespace ct

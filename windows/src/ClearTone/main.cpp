#include "App/TrayIconManager.h"
#include "Core/Logging/CTLog.h"
#include "Core/Networking/HelperProcessManager.h"
#include "Core/Persistence/StoragePaths.h"
#include "Core/Platform/SingleInstance.h"
#include "Core/Platform/WindowsShortcuts.h"
#include "MainWindow.h"
#include "DesignSystem/SmoothMenuStyle.h"
#include "Playback/PlayerController.h"

#include <QApplication>
#include <QDir>
#include <QElapsedTimer>
#include <QMessageBox>
#include <QPixmapCache>
#include <QTemporaryFile>
#include <QStyleFactory>
#include <QTimer>

namespace {

/// 冒烟成功必须包含「本地 helper 完成带 token 的认证健康检查」。
/// 仅窗口存活或进程文件存在都不算就绪；失败/超时给出非零退出码。
ct::Task<void> runSmokeTest(int seconds, int& exitCode)
{
    QElapsedTimer timer;
    timer.start();
    try {
        co_await ct::HelperProcessManager::shared().startIfNeeded(ct::CancellationToken::none());
    } catch (const ct::MusicException& error) {
        exitCode = 2;
        ct::CTLog::helper().error(
            QStringLiteral("冒烟失败：本地服务未就绪：%1").arg(error.userFacingMessage()));
        QCoreApplication::exit(exitCode);
        co_return;
    } catch (...) {
        exitCode = 2;
        ct::CTLog::helper().error(QStringLiteral("冒烟失败：本地服务启动异常"));
        QCoreApplication::exit(exitCode);
        co_return;
    }

    const qint64 deadline = timer.elapsed() + qint64(seconds) * 1000;
    while (timer.elapsed() < deadline) {
        co_await ct::Delay(100, ct::CancellationToken::none());
    }
    co_await ct::HelperProcessManager::shared().stop();
    exitCode = 0;
    ct::CTLog::general().info(QStringLiteral("冒烟通过：本地服务健康检查成功"));
    QCoreApplication::exit(0);
}

} // namespace

int main(int argc, char** argv)
{
    if (const auto exitCode = ct::windowsShortcuts::runCommandLine(argc, argv)) return *exitCode;
#ifdef Q_OS_WIN
    // DirectWrite maps the entire installed font collection on first text paint
    // (~135MB private + ~300MB mapped on machines with many CJK fonts), while GDI
    // disables antialiasing at small UI font sizes. FreeType keeps the ~26MB
    // low-memory footprint and renders smooth antialiased text across the UI.
    if (qEnvironmentVariableIsEmpty("QT_QPA_PLATFORM"))
        qputenv("QT_QPA_PLATFORM", "windows:fontengine=freetype");
#endif
    QApplication app(argc, argv);
    QApplication::setQuitOnLastWindowClosed(false);
    QApplication::setApplicationName(QStringLiteral("ClearTone"));
    QApplication::setApplicationVersion(QStringLiteral(CT_APP_VERSION));
    QApplication::setOrganizationName(QStringLiteral("ClearTone"));
    QApplication::setWindowIcon(ct::TrayIconManager::applicationIcon());
#ifdef Q_OS_WIN
    const QString storageRoot = ct::StoragePaths::root();
    QTemporaryFile storageProbe(QDir(storageRoot).filePath(QStringLiteral(".write-test-XXXXXX")));
    if (!QDir().mkpath(storageRoot) || !storageProbe.open()) {
        QMessageBox::critical(nullptr, QStringLiteral("澄音 ClearTone"),
            QStringLiteral("无法写入便携版数据目录：\n%1\n\n请将应用解压到有写入权限的文件夹后再运行。")
                .arg(QDir::toNativeSeparators(storageRoot)));
        return 1;
    }
    storageProbe.remove();
#endif
    QApplication::setStyle(new ct::ui::SmoothMenuStyle(QStyleFactory::create(QStringLiteral("Fusion"))));
    QPixmapCache::setCacheLimit(2048);

    // CI / 打包后的启动冒烟：正常建窗跑一段时间再退出；崩溃会以非 0 退出码暴露。
    int smokeSeconds = 0;
    const QStringList arguments = QCoreApplication::arguments();
    const int smokeIndex = arguments.indexOf(QStringLiteral("--smoke-test"));
    if (smokeIndex >= 0) {
        smokeSeconds = 20;
        if (smokeIndex + 1 < arguments.size()) {
            bool ok = false;
            const int parsed = arguments.at(smokeIndex + 1).toInt(&ok);
            if (ok && parsed > 0) smokeSeconds = parsed;
        }
    }

    ct::SingleInstance instance(ct::StoragePaths::root());
    if (smokeSeconds == 0 && !instance.acquire()) return 0;

    ct::MainWindow window;
    ct::TrayIconManager::shared().initialize(&window);
    window.show();
    instance.onActivateRequested = [] { ct::TrayIconManager::shared().showMainWindow(); };

    QObject::connect(&app, &QCoreApplication::aboutToQuit, [] {
        try {
            ct::PlayerController::shared().persistNow();
        } catch (...) {
        }
        // 冒烟路径已在退出前 co_await stop；普通退出仍触发异步收尾。
        ct::detach(ct::HelperProcessManager::shared().stop());
    });

    int smokeExitCode = 0;
    if (smokeSeconds > 0) {
        ct::CTLog::general().info(
            QStringLiteral("冒烟测试模式：等待本地服务就绪，至少运行 %1 秒").arg(smokeSeconds));
        // 首轮必须等事件循环真正开始：启动失败若在 exec() 前调用 exit()，
        // Qt 会忽略这次退出请求，测试进程将永远不结束。
        QTimer::singleShot(0, &app, [smokeSeconds, &smokeExitCode] {
            ct::detach(runSmokeTest(smokeSeconds, smokeExitCode));
        });
        QTimer::singleShot(45000, &app, [&app, &smokeExitCode] {
            if (smokeExitCode == 0) {
                smokeExitCode = 3;
                ct::CTLog::helper().error(QStringLiteral("冒烟超时：本地服务未完成就绪"));
                app.exit(3);
            }
        });
    }

    const int appExitCode = app.exec();
    return smokeSeconds > 0 ? smokeExitCode : appExitCode;
}

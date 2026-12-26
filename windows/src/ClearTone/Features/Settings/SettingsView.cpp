#include "Features/Settings/SettingsView.h"

#include "App/AppState.h"
#include "Core/Models/MusicModels.h"
#include "Core/Persistence/PersistenceStore.h"
#include "Core/Updates/WindowsRelease.h"
#include "DesignSystem/CTTheme.h"
#include "DesignSystem/L10n.h"
#include "Features/Shared/PageFactory.h"
#include "Features/Shared/UIComponents.h"
#include "Playback/AudioCacheManager.h"
#include "Playback/PlayerController.h"
#include "Playback/SongQuality.h"

#include <QCheckBox>
#include <QComboBox>
#include <QCoreApplication>
#include <QDesktopServices>
#include <QDoubleSpinBox>
#include <QFrame>
#include <QGuiApplication>
#include <QHBoxLayout>
#include <QLabel>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QNetworkRequest>
#include <QPushButton>
#include <QScrollArea>
#include <QStyleHints>
#include <QVBoxLayout>

#include <cmath>

namespace ct {

namespace {

QLabel* hint(const QString& text)
{
    auto* label = ui::secondaryLabel(text);
    label->setWordWrap(true);
    return label;
}

QLabel* rowTitle(const QString& text)
{
    auto* label = new QLabel(text);
    label->setStyleSheet(
        QStringLiteral("color: %1; font-weight: 500;").arg(CTColors::textPrimary().name()));
    return label;
}

// 一行设置：左边名称与说明，右边控件。
QWidget* settingRow(QLabel* title, QLabel* detail, QWidget* control)
{
    auto* row = new QWidget();
    auto* layout = new QHBoxLayout(row);
    layout->setContentsMargins(0, 0, 0, 0);
    layout->setSpacing(CTSpacing::Lg);
    auto* text = new QVBoxLayout();
    text->setSpacing(CTSpacing::Xs);
    text->addWidget(title);
    if (detail) text->addWidget(detail);
    layout->addLayout(text, 1);
    if (control) {
        control->setAccessibleName(title->text());
        layout->addWidget(control, 0, Qt::AlignVCenter);
    }
    return row;
}

// 复选框自带可点击的文字，说明与文字左对齐。
QWidget* checkRow(QCheckBox* box, const QString& detail)
{
    auto* row = new QWidget();
    auto* layout = new QVBoxLayout(row);
    layout->setContentsMargins(0, 0, 0, 0);
    layout->setSpacing(0);
    layout->addWidget(box);
    if (!detail.isEmpty()) {
        auto* label = hint(detail);
        label->setContentsMargins(26, 0, 0, 0);
        layout->addWidget(label);
    }
    return row;
}

QWidget* section(const QString& title, QWidget* content)
{
    auto* container = new QWidget();
    auto* layout = new QVBoxLayout(container);
    layout->setContentsMargins(0, 0, 0, 0);
    layout->setSpacing(CTSpacing::Sm);
    layout->addWidget(ui::titleLabel(title, CTTypography::SectionTitle, true));

    auto* frame = new QFrame(container);
    frame->setObjectName(QStringLiteral("ctCard"));
    frame->setStyleSheet(QStringLiteral("QFrame#ctCard { background: %1; border-radius: %2px; }")
                             .arg(CTColors::panel().name())
                             .arg(CTRadius::Medium));
    auto* cardLayout = new QVBoxLayout(frame);
    cardLayout->setContentsMargins(CTSpacing::Lg, CTSpacing::Lg, CTSpacing::Lg, CTSpacing::Lg);
    cardLayout->addWidget(content);
    layout->addWidget(frame);
    return container;
}

int qualityIndex(QualityLevel level)
{
    if (level == songQualityPolicy::autoLevel) return 0;
    const QList<QualityLevel>& levels = songQualityPolicy::selectableLevels;
    for (int index = 0; index < levels.size(); ++index) {
        if (levels[index] == level) return index + 1;
    }
    return 0;
}

QualityLevel qualityFromIndex(int index)
{
    if (index <= 0) return songQualityPolicy::autoLevel;
    const QList<QualityLevel>& levels = songQualityPolicy::selectableLevels;
    return index - 1 < levels.size() ? levels[index - 1] : songQualityPolicy::autoLevel;
}

} // namespace

SettingsView::SettingsView(QWidget* parent)
    : QWidget(parent)
{
    buildUi();
    loadSettings();

    m_appObserver = AppState::shared().changed.subscribe([this] {
        updateAccount();
        updateAutoQualityLabel();
    });
}

SettingsView::~SettingsView()
{
    *m_alive = false;
    AppState::shared().changed.unsubscribe(m_appObserver);
}

void SettingsView::showEvent(QShowEvent* event)
{
    QWidget::showEvent(event);
    loadSettings();
}

void SettingsView::buildUi()
{
    setObjectName(QStringLiteral("ctSettingsView"));
    setStyleSheet(QStringLiteral("QWidget#ctSettingsView { background: %1; }")
                      .arg(CTColors::background().name()));

    auto* root = new QVBoxLayout(this);
    root->setContentsMargins(0, 0, 0, 0);
    root->setSpacing(0);

    auto* titleStack = new QWidget(this);
    auto* titleLayout = new QVBoxLayout(titleStack);
    titleLayout->setContentsMargins(0, 0, 0, 0);
    titleLayout->setSpacing(CTSpacing::Xs);
    titleLayout->addWidget(ui::titleLabel(QStringLiteral("设置"), CTTypography::PageTitle, true));
    titleLayout->addWidget(ui::secondaryLabel(QStringLiteral("更改会自动保存")));

    auto* header = new QWidget(this);
    auto* headerLayout = new QHBoxLayout(header);
    headerLayout->setContentsMargins(CTSpacing::Xl, CTSpacing::Xl, CTSpacing::Xl, CTSpacing::Lg);
    headerLayout->addWidget(titleStack);
    headerLayout->addStretch(1);
    root->addWidget(header);

    auto* body = new QWidget();
    auto* bodyLayout = new QVBoxLayout(body);
    bodyLayout->setContentsMargins(CTSpacing::Xl, 0, CTSpacing::Xl, CTSpacing::Xl);
    bodyLayout->setSpacing(CTSpacing::Xl);
    buildSections(body);
    bodyLayout->addStretch(1);

    auto* scroll = ui::scrollWrapper(body);
    scroll->setParent(this);
    root->addWidget(scroll, 1);
}

void SettingsView::buildSections(QWidget* body)
{
    auto* bodyLayout = qobject_cast<QVBoxLayout*>(body->layout());

    m_themeBox = new QComboBox();
    m_themeBox->addItems({QStringLiteral("跟随系统"), QStringLiteral("深色"), QStringLiteral("浅色")});
    m_resumeBox = new QCheckBox(QStringLiteral("记住上次播放进度"));
    m_cacheBox = new QCheckBox(QStringLiteral("缓存播放过的歌曲"));
    m_qualityBox = new QComboBox();
    m_closeBox = new QComboBox();
    for (const CloseBehavior behavior :
        {CloseBehavior::KeepPlaying, CloseBehavior::MinimizeToMenuBar, CloseBehavior::Quit}) {
        m_closeBox->addItem(closeBehavior::displayName(behavior));
    }
    m_menuBarBox = new QCheckBox(QStringLiteral("始终显示系统托盘图标"));
    m_miniTopBox = new QCheckBox(QStringLiteral("迷你播放器保持在最前"));
    m_performanceBox = new QComboBox();
    for (const PerformanceMode mode :
        {PerformanceMode::Auto, PerformanceMode::Saver, PerformanceMode::Quality, PerformanceMode::Static}) {
        m_performanceBox->addItem(performanceMode::displayName(mode));
    }
    m_offsetBox = new QDoubleSpinBox();
    m_offsetBox->setRange(-10, 10);
    m_offsetBox->setSingleStep(0.1);
    m_offsetBox->setDecimals(1);
    m_offsetBox->setFixedWidth(120);
    m_offsetBox->setSuffix(QStringLiteral(" 秒"));
    for (QComboBox* box : {m_themeBox, m_qualityBox, m_closeBox, m_performanceBox}) box->setFixedWidth(200);

    m_closeHint = ui::secondaryLabel(QString());
    m_closeHint->setWordWrap(true);
    m_offsetDescription = hint(QString());
    m_cacheSizeText = rowTitle(QString());

    auto makeGroup = [bodyLayout](const QString& title, const QList<QWidget*>& rows) {
        auto* group = new QWidget();
        auto* layout = new QVBoxLayout(group);
        layout->setContentsMargins(0, 0, 0, 0);
        layout->setSpacing(CTSpacing::Md);
        for (int index = 0; index < rows.size(); ++index) {
            if (index > 0) layout->addWidget(ui::separator());
            layout->addWidget(rows[index]);
        }
        bodyLayout->addWidget(section(title, group));
    };

    makeGroup(QStringLiteral("外观"),
        {settingRow(rowTitle(QStringLiteral("主题")), nullptr, m_themeBox),
            settingRow(rowTitle(QStringLiteral("动画性能")),
                hint(QStringLiteral("选择「节能」可减少正在播放页背景动画的耗电。")), m_performanceBox)});

    m_clearCacheButton = ui::ghostButton(QStringLiteral("清除缓存"));
    makeGroup(QStringLiteral("播放"),
        {settingRow(rowTitle(QStringLiteral("默认音质")),
             hint(QStringLiteral("「自动」会为 VIP 账号选择无损，其他账号选择极高。已缓存的歌曲会优先播放缓存。")),
             m_qualityBox),
            checkRow(m_resumeBox, QStringLiteral("重新打开后，从上次停下的位置继续播放。")),
            settingRow(rowTitle(QStringLiteral("歌词时间")), m_offsetDescription, m_offsetBox)});

    makeGroup(QStringLiteral("缓存"),
        {checkRow(m_cacheBox,
             QStringLiteral("再次播放时打开更快，也更省流量。缓存音质为 128 kbps，保留 7 天。")),
            settingRow(m_cacheSizeText, nullptr, m_clearCacheButton)});

    makeGroup(QStringLiteral("窗口"),
        {settingRow(rowTitle(QStringLiteral("关闭窗口时")), m_closeHint, m_closeBox),
            checkRow(m_menuBarBox, QString()), checkRow(m_miniTopBox, QString())});

    auto* account = new QWidget();
    auto* accountLayout = new QHBoxLayout(account);
    accountLayout->setContentsMargins(0, 0, 0, 0);
    m_accountText = new QLabel();
    m_accountText->setStyleSheet(QStringLiteral("color: %1;").arg(CTColors::textPrimary().name()));
    accountLayout->addWidget(m_accountText);
    accountLayout->addStretch(1);
    m_logoutButton = ui::ghostButton(L10n::Common::Logout);
    accountLayout->addWidget(m_logoutButton);
    bodyLayout->addWidget(section(QStringLiteral("账号"), account));

    auto* about = new QWidget();
    auto* aboutLayout = new QVBoxLayout(about);
    aboutLayout->setContentsMargins(0, 0, 0, 0);
    aboutLayout->setSpacing(CTSpacing::Xs);
    const QString version = QCoreApplication::applicationVersion();
    auto* versionLabel = new QLabel(version.isEmpty() ? QStringLiteral("澄音 " CT_APP_VERSION)
                                                       : QStringLiteral("澄音 %1").arg(version));
    versionLabel->setStyleSheet(QStringLiteral("color: %1;").arg(CTColors::textPrimary().name()));
    aboutLayout->addWidget(versionLabel);
    auto* updateRow = new QWidget(about);
    auto* updateLayout = new QHBoxLayout(updateRow);
    updateLayout->setContentsMargins(0, 0, 0, 0);
    m_updateButton = ui::ghostButton(QStringLiteral("检查更新"));
    m_updateButton->setObjectName(QStringLiteral("ctCheckUpdates"));
    m_downloadButton = ui::accentButton(QStringLiteral("前往下载"));
    m_downloadButton->hide();
    updateLayout->addWidget(m_updateButton);
    updateLayout->addWidget(m_downloadButton);
    updateLayout->addStretch(1);
    aboutLayout->addWidget(updateRow);
    m_updateHint = ui::secondaryLabel(QString());
    m_updateHint->hide();
    aboutLayout->addWidget(m_updateHint);
    aboutLayout->addWidget(hint(QStringLiteral("第三方网易云音乐客户端，与网易公司无关联。")));
    bodyLayout->addWidget(section(QStringLiteral("关于"), about));

    connect(m_themeBox, &QComboBox::currentIndexChanged, this, [this] { save(); });
    connect(m_resumeBox, &QCheckBox::toggled, this, [this] { save(); });
    connect(m_cacheBox, &QCheckBox::toggled, this, [this] { save(); });
    connect(m_qualityBox, &QComboBox::currentIndexChanged, this, [this] { save(); });
    connect(m_closeBox, &QComboBox::currentIndexChanged, this, [this] {
        updateCloseHint();
        save();
    });
    connect(m_menuBarBox, &QCheckBox::toggled, this, [this] { save(); });
    connect(m_miniTopBox, &QCheckBox::toggled, this, [this] { save(); });
    connect(m_performanceBox, &QComboBox::currentIndexChanged, this, [this] { save(); });
    connect(m_offsetBox, &QDoubleSpinBox::valueChanged, this, [this] {
        updateOffsetDescription();
        save();
    });
    connect(m_clearCacheButton, &QPushButton::clicked, this, [this] {
        AudioCacheManager::shared().clearAll();
        updateCacheSize();
    });
    connect(m_logoutButton, &QPushButton::clicked, this, [this] { detach(logoutAsync()); });
    connect(m_updateButton, &QPushButton::clicked, this, [this] { checkForUpdates(); });
}

void SettingsView::checkForUpdates()
{
    if (!m_updateClient) m_updateClient = new QNetworkAccessManager(this);
    m_updateButton->setEnabled(false);
    m_downloadButton->hide();
    m_updateHint->show();
    m_updateHint->setText(QStringLiteral("正在检查更新…"));
    QNetworkRequest request(QUrl(QStringLiteral("https://api.github.com/repos/EdmundFu-233/ClearTone/releases/latest")));
    request.setRawHeader("User-Agent", "ClearTone-Windows");
    request.setTransferTimeout(10000);
    QNetworkReply* reply = m_updateClient->get(request);
    connect(reply, &QNetworkReply::finished, this, [this, reply] {
        m_updateButton->setEnabled(true);
        const QByteArray data = reply->read(128 * 1024);
        const bool success = reply->error() == QNetworkReply::NoError
            && reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt() == 200
            && reply->bytesAvailable() == 0;
        reply->deleteLater();
        const auto release = success ? updates::parseLatestRelease(data) : std::nullopt;
        if (!release) {
            m_updateHint->setText(QStringLiteral("检查更新失败，请稍后重试。"));
            return;
        }
        const QString installed = QCoreApplication::applicationVersion().isEmpty()
            ? QStringLiteral(CT_APP_VERSION) : QCoreApplication::applicationVersion();
        if (!updates::isNewer(release->version, installed)) {
            m_updateHint->setText(QStringLiteral("已是最新版本。"));
        } else if (release->downloadUrl.isEmpty()) {
#if defined(Q_PROCESSOR_ARM_64)
            m_updateHint->setText(QStringLiteral("发现新版本 %1，暂时没有 Windows ARM64 安装包。").arg(release->version));
#else
            m_updateHint->setText(QStringLiteral("发现新版本 %1，暂时没有 Windows x64 安装包。").arg(release->version));
#endif
        } else {
            m_updateHint->setText(QStringLiteral("发现新版本 %1。").arg(release->version));
            m_downloadButton->show();
            m_downloadButton->disconnect(this);
            connect(m_downloadButton, &QPushButton::clicked, this, [url = release->downloadUrl] {
                QDesktopServices::openUrl(url);
            });
        }
    });
}

void SettingsView::loadSettings()
{
    const QJsonValue stored = PersistenceStore::shared().loadSetting(QStringLiteral("appSettings"));
    m_settings = stored.isObject() ? AppSettings::fromJson(stored.toObject()) : AppSettings();

    m_loading = true;
    m_themeBox->setCurrentIndex(qBound(0, static_cast<int>(m_settings.themeMode), 2));
    m_resumeBox->setChecked(m_settings.resumePlaybackOnLaunch);
    m_cacheBox->setChecked(m_settings.audioCacheEnabled);

    m_qualityBox->clear();
    m_qualityBox->addItem(autoQualityLabel());
    for (const QualityLevel level : songQualityPolicy::selectableLevels) {
        m_qualityBox->addItem(quality::displayName(level));
    }
    m_qualityBox->setCurrentIndex(qualityIndex(m_settings.preferredQuality));

    m_closeBox->setCurrentIndex(qBound(0, static_cast<int>(m_settings.closeBehavior), 2));
    m_menuBarBox->setChecked(m_settings.menuBarAlwaysVisible);
    m_miniTopBox->setChecked(m_settings.miniPlayerAlwaysOnTop);
    m_performanceBox->setCurrentIndex(qBound(0, static_cast<int>(m_settings.performanceMode), 3));
    m_offsetBox->setValue(m_settings.lyricOffset);
    m_loading = false;

    updateAccount();
    updateCloseHint();
    updateOffsetDescription();
    updateCacheSize();
}

void SettingsView::save()
{
    if (m_loading) return;

    m_settings.themeMode = static_cast<CTThemeMode>(qBound(0, m_themeBox->currentIndex(), 2));
    m_settings.resumePlaybackOnLaunch = m_resumeBox->isChecked();
    m_settings.audioCacheEnabled = m_cacheBox->isChecked();
    m_settings.preferredQuality = qualityFromIndex(m_qualityBox->currentIndex());
    m_settings.closeBehavior = static_cast<CloseBehavior>(qBound(0, m_closeBox->currentIndex(), 2));
    m_settings.menuBarAlwaysVisible = m_menuBarBox->isChecked();
    m_settings.miniPlayerAlwaysOnTop = m_miniTopBox->isChecked();
    m_settings.performanceMode =
        static_cast<PerformanceMode>(qBound(0, m_performanceBox->currentIndex(), 3));
    m_settings.lyricOffset = m_offsetBox->value();

    PersistenceStore::shared().saveSetting(QStringLiteral("appSettings"), m_settings.toJson());
    AudioCacheManager::shared().setEnabled(m_settings.audioCacheEnabled);
    PlayerController::shared().setRequestedQuality(m_settings.preferredQuality);
    CTTheme::apply(m_settings.themeMode);
}

void SettingsView::updateCloseHint()
{
    m_closeHint->setText(closeBehavior::help(static_cast<CloseBehavior>(qBound(0, m_closeBox->currentIndex(), 2))));
}

void SettingsView::updateOffsetDescription()
{
    const double value = m_offsetBox->value();
    if (std::abs(value) < 0.001) {
        m_offsetDescription->setText(QStringLiteral("歌词与声音不同步时调整。正值提前，负值延后。"));
    } else if (value > 0) {
        m_offsetDescription->setText(QStringLiteral("歌词提前 %1 秒").arg(value, 0, 'f', 1));
    } else {
        m_offsetDescription->setText(QStringLiteral("歌词延后 %1 秒").arg(-value, 0, 'f', 1));
    }
}

void SettingsView::updateCacheSize()
{
    m_cacheSizeText->setText(
        QStringLiteral("已使用 %1").arg(AudioCacheManager::shared().formattedTotalSize()));
    m_clearCacheButton->setEnabled(AudioCacheManager::shared().totalCacheBytes() > 0);
}

void SettingsView::updateAccount()
{
    const AppState& app = AppState::shared();
    if (app.isLoggedIn()) {
        const std::optional<AccountInfo> account = app.account();
        m_accountText->setText(account && !account->nickname.isEmpty() ? account->nickname
                                                                       : QStringLiteral("已登录"));
    } else {
        m_accountText->setText(QStringLiteral("未登录"));
    }
    m_logoutButton->setVisible(app.isLoggedIn());
}

void SettingsView::updateAutoQualityLabel()
{
    if (m_qualityBox->count() == 0) return;
    m_qualityBox->setItemText(0, autoQualityLabel());
}

QString SettingsView::autoQualityLabel() const
{
    const bool isVIP = PlayerController::shared().isAccountVIP();
    const QualityLevel resolved = songQualityPolicy::defaultLevel(isVIP);
    return isVIP ? QStringLiteral("自动（VIP %1）").arg(quality::displayName(resolved))
                 : QStringLiteral("自动（%1）").arg(quality::displayName(resolved));
}

Task<void> SettingsView::logoutAsync()
{
    auto alive = m_alive;
    try {
        co_await AppState::shared().performLogout();
    } catch (const MusicException&) {
    }
    if (!*alive) co_return;
    updateAccount();
    co_return;
}

CT_REGISTER_PAGE(Page::Settings, SettingsView);

} // namespace ct

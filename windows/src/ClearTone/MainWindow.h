#pragma once

#include "App/AppState.h"
#include "App/PlayerBarModel.h"
#include "Features/Shared/UIComponents.h"

#include <QHash>
#include <QMainWindow>
#include <QPointer>
#include <QString>

#include <functional>

class QCloseEvent;
class QFrame;
class QKeyEvent;
class QLabel;
class QListWidget;
class QMenu;
class QPushButton;
class QResizeEvent;
class QShowEvent;
class QSlider;
class QStackedWidget;
class QVBoxLayout;
class QWidget;

namespace ct {

class CoverImage;

// 主窗口。
class MainWindow : public QMainWindow {
    Q_OBJECT

public:
    explicit MainWindow(QWidget* parent = nullptr);
    ~MainWindow() override;

    PlayerBarModel& bar() { return m_bar; }
    const PlayerBarModel& bar() const { return m_bar; }

    bool isUiSuspended() const { return m_uiSuspended; }
    void suspendUiToBackground();
    void restoreUiFromBackground();

protected:
    void closeEvent(QCloseEvent* event) override;
    void resizeEvent(QResizeEvent* event) override;
    void changeEvent(QEvent* event) override;
    void showEvent(QShowEvent* event) override;
    void keyPressEvent(QKeyEvent* event) override;
    bool eventFilter(QObject* watched, QEvent* event) override;
    bool nativeEvent(const QByteArray& eventType, void* message, qintptr* result) override;

private:
    void buildUi();
    void resetUiPointers();
    QWidget* buildSidebar(QWidget* parent);
    QWidget* buildContentColumn(QWidget* parent);
    QWidget* buildPlayerBar(QWidget* parent);
    void buildOverlays();
    void applyTheme();
    void subscribeEvents();
    void refreshAll();

    void showPage(Page page);
    void rebuildSidebarItems();
    void syncSidebarSelection();
    void syncPlaylists();
    void updatePlaylistHighlight();
    void updateAccountArea();
    void updateOverlays();
    void updateOverlayGeometry();
    void updateResponsiveGeometry();

    void updateBarSong();
    void updateBarTransport();
    void updateBarProgress();
    void updateBarVolume();
    void updateBarRate();
    void updateSleepButton();
    void updateMuteGlyph();
    void updateProgressTooltip();

    bool handleKeyPress(QKeyEvent* event, QWidget* target);
    bool isTextInputFocused() const;
    bool switchToSidebar(QChar digit);
    void toggleCurrentLike(bool requireWritePermission);
    void populateSleepMenu(QMenu* menu);
    void populateRateMenu(QMenu* menu);
    void openSleepMenu();
    void openRateMenu();
    void focusSearch();
    void populateNavigationMenu(QMenu* menu);
    void populatePlaybackMenu(QMenu* menu);
    void cycleQuality();

    PlayerBarModel m_bar;
    QList<std::function<void()>> m_unsubscribers;

    bool m_startupCompleted = false;
    bool m_uiSuspended = false;
    bool m_syncingSidebar = false;
    bool m_syncingVolume = false;
    bool m_progressDragging = false;
    QPointer<QWidget> m_inputWithPreedit;
    QString m_lastProgressTip;
    Page m_shownPage = Page::Discover;
    QString m_playlistSignature;

    QListWidget* m_sidebarList = nullptr;
    QWidget* m_playlistPanel = nullptr;
    QVBoxLayout* m_playlistLayout = nullptr;
    QHash<QString, QPushButton*> m_playlistButtons;

    QWidget* m_accountButton = nullptr;
    CoverImage* m_accountAvatar = nullptr;
    ui::ElidedLabel* m_accountName = nullptr;
    ui::ElidedLabel* m_accountHint = nullptr;

    QPushButton* m_backButton = nullptr;
    QLabel* m_pageTitle = nullptr;
    QPushButton* m_settingsButton = nullptr;
    QPushButton* m_navigationMenu = nullptr;
    QPushButton* m_searchButton = nullptr;
    QLabel* m_searchKey = nullptr;
    QWidget* m_sidebar = nullptr;
    QWidget* m_sidebarHeader = nullptr;
    QLabel* m_playlistHeading = nullptr;
    QWidget* m_transportGroup = nullptr;
    QPushButton* m_barMore = nullptr;
    QStackedWidget* m_content = nullptr;

    CoverImage* m_barCover = nullptr;
    ui::ElidedLabel* m_barTitle = nullptr;
    ui::ElidedLabel* m_barArtist = nullptr;
    QPushButton* m_expandButton = nullptr;
    QPushButton* m_titleButton = nullptr;
    QPushButton* m_likeButton = nullptr;
    QPushButton* m_addToPlaylistButton = nullptr;
    QPushButton* m_prevButton = nullptr;
    QPushButton* m_playPauseButton = nullptr;
    QPushButton* m_nextButton = nullptr;
    QLabel* m_currentTimeLabel = nullptr;
    QSlider* m_progressSlider = nullptr;
    QLabel* m_durationLabel = nullptr;
    QPushButton* m_sleepButton = nullptr;
    QPushButton* m_modeButton = nullptr;
    QPushButton* m_queueButton = nullptr;
    QPushButton* m_rateButton = nullptr;
    QPushButton* m_qualityButton = nullptr;
    QPushButton* m_muteButton = nullptr;
    QSlider* m_volumeSlider = nullptr;

    QPointer<QWidget> m_activeOverlay;
    QHash<QWidget*, QPointer<QWidget>> m_overlayReturnFocus;
    QFrame* m_nowPlayingOverlay = nullptr;
    QFrame* m_queueOverlay = nullptr;
    QFrame* m_loginOverlay = nullptr;
    ui::ElidedLabel* m_nowPlayingTitle = nullptr;
};

} // namespace ct

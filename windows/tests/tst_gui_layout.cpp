#include <QtTest>
#include <QAccessible>
#include <QComboBox>
#include <QMessageBox>
#include <QDir>
#include <QFocusEvent>
#include <QFontDatabase>
#include <QLineEdit>
#include <QMenu>
#include <QListWidget>
#include <QRawFont>
#include <QScreen>
#include <QScrollArea>
#include <QScrollBar>
#include <QSlider>
#include <QStackedWidget>
#include <QStyleFactory>
#include <QVBoxLayout>
#include "App/AppState.h"
#include "Core/Networking/HelperProcessManager.h"
#include "DesignSystem/CTTheme.h"
#include "DesignSystem/CoverImage.h"
#include "DesignSystem/FlowLayout.h"
#include "DesignSystem/SmoothMenuStyle.h"
#include "Features/Shared/PageFactory.h"
#include "Features/Shared/UIComponents.h"
#include "MainWindow.h"
#include "Playback/PlayerController.h"

#include <cmath>

using namespace ct;

class GuiLayoutTests : public QObject {
    Q_OBJECT
private:
    std::unique_ptr<MainWindow> m_window;
    void capture(const QString& name, QWidget* widget)
    {
        const QString directory = qEnvironmentVariable("CT_GUI_SCREENSHOTS");
        if (directory.isEmpty()) return;
        QDir().mkpath(directory);
        QVERIFY(widget->grab().save(QDir(directory).filePath(name + QStringLiteral(".png"))));
    }
private slots:
    void initTestCase()
    {
        QVERIFY(!qEnvironmentVariableIsEmpty("CLEARTONE_TEST_STORAGE_DIR"));
        const auto missing = QDir::tempPath() + QStringLiteral("/cleartone-gui-helper-empty");
        QDir().mkpath(missing);
        qputenv("CLEARTONE_HELPER_ROOT", missing.toUtf8());
        qputenv("CLEARTONE_HELPER_NODE", "/nonexistent/node");
        QApplication::setStyle(new ui::SmoothMenuStyle(QStyleFactory::create("Fusion")));
        AppState::shared().switchToTopLevel(Page::Recent);
        m_window = std::make_unique<MainWindow>();
        m_window->show();
        QTest::qWait(40);
    }
    void iconsDoNotRequireWindowsFonts()
    {
        CTTheme::apply(CTThemeMode::Light);
        QVERIFY(QFontDatabase::families().contains(QStringLiteral("lucide")));
        const auto font = QRawFont::fromFont(QFont(QStringLiteral("lucide"), 20));
        for (Page page : page::sidebarPages()) {
            const auto glyphs = font.glyphIndexesForString(page::glyph(page));
            QCOMPARE(glyphs.size(), 1);
            QVERIFY(glyphs.first() != 0);
        }
        QVERIFY(!CTTheme::icon(page::glyph(Page::Search)).isNull());
    }
    void systemFrameAndAccountKeepTheirLayout()
    {
        QVERIFY(!m_window->windowFlags().testFlag(Qt::FramelessWindowHint));
        QVERIFY(m_window->windowFlags().testFlag(Qt::WindowSystemMenuHint));
        m_window->resize(900, 560);
        QTest::qWait(20);
        auto* avatar = m_window->findChild<CoverImage*>(QStringLiteral("ctAccountAvatar"));
        QVERIFY(avatar);
        QCOMPARE(avatar->size(), QSize(38, 38));
        auto* sidebar = m_window->findChild<QWidget*>(QStringLiteral("ctSidebar"));
        QVERIFY(sidebar);
        const QRect avatarRect(avatar->mapTo(sidebar, QPoint()), avatar->size());
        QVERIFY2(sidebar->rect().contains(avatarRect), qPrintable(QStringLiteral("sidebar=%1x%2 avatar=%3,%4 %5x%6 button=%7x%8")
            .arg(sidebar->width()).arg(sidebar->height()).arg(avatarRect.x()).arg(avatarRect.y())
            .arg(avatarRect.width()).arg(avatarRect.height())
            .arg(avatar->parentWidget()->width()).arg(avatar->parentWidget()->height())));
        auto* hint = m_window->findChild<ui::ElidedLabel*>(QStringLiteral("ctAccountHint"));
        QVERIFY(hint);
        QVERIFY(hint->isVisible());
        QCOMPARE(hint->text(), hint->fullText());
        QVERIFY(avatar->parentWidget()->rect().contains(avatar->geometry()));
        QVERIFY(hint->parentWidget()->rect().contains(hint->geometry()));
        auto* name = avatar->parentWidget()->findChild<ui::ElidedLabel*>();
        QVERIFY(name);
        name->setFullText(QStringLiteral("一位拥有非常非常非常非常长昵称的测试账号"));
        m_window->resize(900, 560);
        QTest::qWait(20);
        QCOMPARE(avatar->size(), QSize(38, 38));
        QVERIFY(!name->text().isEmpty());
        QVERIFY(name->text().size() < name->fullText().size());
        QVERIFY(name->parentWidget()->rect().contains(name->geometry()));
        QVERIFY(avatar->parentWidget()->rect().contains(avatar->geometry()));
        name->setFullText(QStringLiteral("未登录"));
    }
    void trayMenuTextUsesOutlinePainting()
    {
        QMenu menu;
        menu.addAction(QStringLiteral("显示主窗口"));
        menu.addAction(QStringLiteral("播放·暂停"));
        QVERIFY(menu.style() != nullptr);
        menu.popup(m_window->mapToGlobal(QPoint(36, 56)));
        QTest::qWait(30);
        capture(QStringLiteral("tray-menu"), &menu);
        menu.close();
    }
    void cardsReflowWithoutHorizontalClipping()
    {
        QList<QWidget*> cards;
        for (int i = 0; i < 12; ++i) {
            Playlist playlist;
            playlist.name = QStringLiteral("这是需要被省略而不能撑开布局的长歌单名称 %1").arg(i);
            cards.append(ui::playlistCard(playlist, [](const Playlist&) {}));
        }
        // 宿主窗口承载网格：顶层窗口会被窗口管理器按屏幕高度截断，
        // 隐藏控件又不会激活内部布局；子控件尺寸不受屏幕限制。
        QWidget host;
        host.resize(1000, 700);
        host.show();
        QTest::qWait(20);
        std::unique_ptr<QWidget> grid(ui::cardGrid(cards));
        grid->setParent(&host);
        grid->show();
        QTest::qWait(20);
        for (int width : {420, 620, 920}) {
            grid->setGeometry(0, 0, width, grid->layout()->heightForWidth(width));
            QTest::qWait(10);
            for (QWidget* card : cards) {
                QVERIFY2(grid->rect().contains(card->geometry()),
                    qPrintable(QStringLiteral("width=%1 grid=%2x%3 card=(%4,%5 %6x%7)")
                                   .arg(width)
                                   .arg(grid->width())
                                   .arg(grid->height())
                                   .arg(card->x())
                                   .arg(card->y())
                                   .arg(card->width())
                                   .arg(card->height())));
                auto* cover = card->findChild<CoverImage*>();
                QVERIFY(cover);
                QCOMPARE(cover->width(), cover->height());
                QVERIFY(card->width() >= 144 && card->width() <= 216);
                for (QWidget* other : cards)
                    if (card != other) QVERIFY(!card->geometry().intersects(other->geometry()));
            }
            capture(QStringLiteral("grid-%1").arg(width), grid.get());
        }
        QVERIFY(grid->layout()->heightForWidth(420) > grid->layout()->heightForWidth(920));
    }
    void detailHeadersReserveSpaceForSongs()
    {
        auto* info = new QWidget();
        auto* infoLayout = new QVBoxLayout(info);
        infoLayout->setContentsMargins(0, 0, 0, 0);
        infoLayout->addWidget(ui::titleElidedLabel(QStringLiteral("非常长的歌单名称，用于验证详情页不会撑开窗口"), 26, true));
        infoLayout->addWidget(ui::secondaryElidedLabel(QString(300, QChar(0x97f3))));
        auto* actions = new QWidget(info);
        auto* flow = new FlowLayout(actions, 8);
        for (const auto& title : {QStringLiteral("播放全部"), QStringLiteral("添加到队列"),
                 QStringLiteral("收藏歌单"), QStringLiteral("重命名"), QStringLiteral("删除歌单")})
            flow->addWidget(ui::ghostButton(title));
        infoLayout->addWidget(actions);
        std::unique_ptr<QWidget> header(ui::detailHeader(std::nullopt, info));
        header->show();
        for (int width : {560, 720, 1000}) {
            header->resize(width, header->layout()->heightForWidth(width));
            QTest::qWait(20);
            QVERIFY(header->height() <= 230);
            for (QPushButton* button : actions->findChildren<QPushButton*>())
                QVERIFY(actions->rect().contains(button->geometry()));
            capture(QStringLiteral("detail-header-%1").arg(width), header.get());
        }
    }
    void longTitlesRemainLiteralAndRecoverOnResize()
    {
        ui::ElidedLabel label(QStringLiteral("<b>超长标题 & artist</b> — 这是完整标题"));
        label.resize(90, 28);
        label.show();
        QTest::qWait(10);
        QCOMPARE(label.textFormat(), Qt::PlainText);
        QVERIFY(label.text() != label.fullText());
        QCOMPARE(label.toolTip(), label.fullText());
        label.resize(800, 28);
        QTest::qWait(10);
        QCOMPARE(label.text(), label.fullText());
    }
    void cardsAreKeyboardOperable()
    {
        m_window->activateWindow();
        ui::CardButton card(m_window.get());
        int clicks = 0;
        card.onClicked = [&clicks] { ++clicks; };
        card.show();
        card.setFocus();
        QTRY_VERIFY(card.hasFocus());
        QTest::keyClick(&card, Qt::Key_Return);
        QTest::keyClick(&card, Qt::Key_Space);
        QCOMPARE(clicks, 2);
        auto* accessible = QAccessible::queryAccessibleInterface(&card);
        QVERIFY(accessible);
        QCOMPARE(accessible->role(), QAccessible::Button);
        QVERIFY(accessible->actionInterface());
        accessible->actionInterface()->doAction(QAccessibleActionInterface::pressAction());
        QCOMPARE(clicks, 3);
    }
    void playerBarFitsAtMinimumWindowSize()
    {
        m_window->resize(900, 560);
        QTest::qWait(20);
        QCOMPARE(m_window->size(), QSize(900, 560));
        auto* bar = m_window->findChild<QWidget*>(QStringLiteral("ctPlayerBar"));
        auto* progress = m_window->findChild<QSlider*>(QStringLiteral("ctProgress"));
        QVERIFY(bar);
        QCOMPARE(bar->height(), 88);
        auto* play = m_window->findChild<QPushButton*>(QStringLiteral("ctPrimaryPlay"));
        QCOMPARE(play->size(), QSize(42, 42));
        auto* sidebar = m_window->findChild<QWidget*>(QStringLiteral("ctSidebar"));
        QCOMPARE(sidebar->width(), 184);
        QVERIFY(progress);
        QVERIFY(progress->width() >= 140);
        for (QPushButton* button : bar->findChildren<QPushButton*>()) {
            if (!button->isVisible()) continue;
            const QRect position(button->mapTo(bar, QPoint()), button->size());
            QVERIFY2(bar->rect().contains(position), qPrintable(button->toolTip()));
        }
        capture(QStringLiteral("recent-900-light"), m_window.get());
    }
    void groupedNavigationStillOpensTheCorrectPage()
    {
        m_window->activateWindow();
        auto* navigation = m_window->findChild<QListWidget*>(QStringLiteral("ctNavigation"));
        QVERIFY(navigation);
        for (int row = 0; row < navigation->count(); ++row) {
            auto* item = navigation->item(row);
            if (!item->data(Qt::UserRole).isValid()) continue;
            navigation->setCurrentRow(row);
            QCOMPARE(AppState::shared().currentPage(), static_cast<Page>(item->data(Qt::UserRole).toInt()));
        }
        QTest::keyClick(m_window.get(), Qt::Key_F, Qt::ControlModifier);
        auto* stack = m_window->findChild<QStackedWidget*>();
        auto* edit = stack->currentWidget()->findChild<QLineEdit*>();
        QVERIFY(edit);
        QCOMPARE(AppState::shared().currentPage(), Page::Search);
        // 无头/CI 环境窗口可能拿不到激活焦点，只在窗口真正激活时断言焦点。
        if (m_window->isActiveWindow()) QTRY_VERIFY(edit->hasFocus());
        QCOMPARE(m_window->size(), QSize(900, 560));
        capture(QStringLiteral("search-assist-900"), m_window.get());
    }
    void themesUpdateExistingPagesWithoutLosingInput()
    {
        AppState::shared().switchToTopLevel(Page::Search);
        auto* stack = m_window->findChild<QStackedWidget*>();
        auto* edit = stack->currentWidget()->findChild<QLineEdit*>();
        QVERIFY(edit);
        auto* assist = stack->currentWidget()->findChild<QScrollArea*>(QStringLiteral("ctSearchAssist"));
        QVERIFY(assist);
        edit->setText(QStringLiteral("未提交的搜索词"));
        QFocusEvent focus(QEvent::FocusIn, Qt::ShortcutFocusReason);
        QCoreApplication::sendEvent(edit, &focus);
        for (auto mode : {CTThemeMode::Dark, CTThemeMode::Light, CTThemeMode::Dark}) {
            CTTheme::apply(mode);
            QTest::qWait(10);
            QCOMPARE(CTColors::isDark(), mode == CTThemeMode::Dark);
            QCOMPARE(qApp->palette().color(QPalette::Window), CTColors::background());
            QCOMPARE(edit->text(), QStringLiteral("未提交的搜索词"));
            QVERIFY(stack->currentWidget()->styleSheet().contains(CTColors::background().name()));
            QTRY_VERIFY(assist->isVisible());
            auto* panel = assist->findChild<QFrame*>(QStringLiteral("ctAssistPanel"));
            auto* bar = stack->currentWidget()->findChild<QFrame*>(QStringLiteral("ctSearchBar"));
            QVERIFY(panel && bar);
            QTRY_VERIFY(panel->height() > 40 && panel->height() < 140);
            QVERIFY(bar->height() < 100);
            capture(mode == CTThemeMode::Dark ? QStringLiteral("search-900-dark") : QStringLiteral("search-900-light"), m_window.get());
        }
    }
    void searchEditingDoesNotReviveClearedQueries()
    {
        auto& app = AppState::shared();
        app.switchToTopLevel(Page::Search);
        auto* page = m_window->findChild<QWidget*>(QStringLiteral("ctSearchView"));
        QVERIFY(page);
        auto* input = page->findChild<QLineEdit*>(QStringLiteral("ctSearchInput"));
        auto* submit = page->findChild<QPushButton*>(QStringLiteral("ctSearchSubmit"));
        auto* clear = page->findChild<QPushButton*>(QStringLiteral("ctSearchClear"));
        auto* assist = page->findChild<QScrollArea*>(QStringLiteral("ctSearchAssist"));
        QVERIFY(input && submit && clear && assist);
        input->setFocus();
        input->setText(QStringLiteral("  已提交  "));
        QTRY_VERIFY(submit->isEnabled());
        submit->click();
        QCOMPARE(app.searchQuery(), QStringLiteral("已提交"));
        QCOMPARE(input->text(), app.searchQuery());
        QVERIFY(!assist->isVisible());

        input->setFocus();
        input->setText(QStringLiteral("新草稿"));
        app.switchToTopLevel(Page::Recent);
        app.switchToTopLevel(Page::Search);
        QTRY_COMPARE(input->text(), QStringLiteral("新草稿"));
        QTRY_VERIFY(assist->isVisible());
        QTest::keyClick(input, Qt::Key_Escape);
        QCOMPARE(input->text(), QStringLiteral("已提交"));
        QVERIFY(!assist->isVisible());

        input->setFocus();
        input->selectAll();
        QTest::keyClick(input, Qt::Key_Backspace);
        QVERIFY(app.searchQuery().isEmpty());
        QVERIFY(!submit->isEnabled() && !clear->isVisible());
        QTRY_VERIFY(assist->isVisible());
        QTRY_VERIFY(page->findChild<QPushButton*>(QStringLiteral("ctClearSearchHistory")));
        auto* history = page->findChild<QPushButton*>(QStringLiteral("ctClearSearchHistory"));
        history->click();
        auto* box = page->findChild<QMessageBox*>(QStringLiteral("ctConfirmClearHistory"));
        QVERIFY(box);
        QCOMPARE(box->defaultButton(), box->escapeButton());
        QTest::keyClick(box, Qt::Key_Escape);
        QTRY_VERIFY(!page->findChild<QMessageBox*>(QStringLiteral("ctConfirmClearHistory")));
        QTRY_VERIFY(page->findChild<QPushButton*>(QStringLiteral("ctClearSearchHistory")));
        capture(QStringLiteral("search-history"), m_window.get());

        input->setText(QStringLiteral("新搜索"));
        QTest::keyClick(input, Qt::Key_Return);
        QCOMPARE(app.searchQuery(), QStringLiteral("新搜索"));
        clear->click();
        app.switchToTopLevel(Page::Recent);
        app.switchToTopLevel(Page::Search);
        QTest::qWait(20);
        QVERIFY(input->text().isEmpty() && app.searchQuery().isEmpty());
        QVERIFY(!submit->isEnabled());
    }

    void songRowsFitLongMetadata()
    {
        SongListView list;
        QList<Song> songs;
        for (int i = 0; i < 8; ++i) {
            Song song;
            song.id = QString::number(i);
            song.title = QStringLiteral("一首有很长名字的音乐 / A very long song title — Live version");
            song.duration = 215;
            song.artists.append(Artist{QStringLiteral("1"), QStringLiteral("一位有很长名字的歌手 Artist"), std::nullopt, {}});
            song.isPlayable = i != 2;
            if (!song.isPlayable) song.unavailableReason = QStringLiteral("当前音源不可播放，请尝试其他歌曲");
            songs.append(song);
        }
        list.setSongs(songs);
        list.resize(430, 360);
        list.show();
        QTest::qWait(20);
        auto* viewport = list.listWidget()->viewport();
        for (auto* label : list.findChildren<ui::ElidedLabel*>()) {
            if (label->mapTo(viewport, QPoint()).y() >= viewport->height()) continue;
            QVERIFY(label->width() > 0);
            QVERIFY(label->mapTo(viewport, QPoint()).x() + label->width() <= viewport->width());
        }
        capture(QStringLiteral("songs-long-titles"), &list);
        list.resize(430, list.contentHeight());
        QTest::qWait(20);
        const QRect last = list.listWidget()->visualItemRect(list.listWidget()->item(songs.size() - 1));
        QVERIFY(list.listWidget()->viewport()->rect().contains(last));
    }
    void selectedNavigationPaintsReadableTextAndVisibleFocus()
    {
        auto* navigation = m_window->findChild<QListWidget*>(QStringLiteral("ctNavigation"));
        QVERIFY(navigation);
        m_window->resize(900, 560);
        AppState::shared().switchToTopLevel(Page::Search);
        m_window->activateWindow();
        navigation->setFocus(Qt::TabFocusReason);
        auto luminance = [](const QColor& color) {
            auto channel = [](double value) { return value <= 0.04045 ? value / 12.92 : std::pow((value + 0.055) / 1.055, 2.4); };
            return 0.2126 * channel(color.redF()) + 0.7152 * channel(color.greenF()) + 0.0722 * channel(color.blueF());
        };
        for (auto mode : {CTThemeMode::Light, CTThemeMode::Dark}) {
            CTTheme::apply(mode);
            QCoreApplication::processEvents();
            const auto group = navigation->isActiveWindow() ? QPalette::Active : QPalette::Inactive;
            const QColor background = navigation->palette().color(group, QPalette::Highlight);
            const QColor foreground = navigation->palette().color(group, QPalette::HighlightedText);
            const double a = luminance(background);
            const double b = luminance(foreground);
            QVERIFY((qMax(a, b) + 0.05) / (qMin(a, b) + 0.05) >= 4.5);
            const auto image = navigation->viewport()->grab().toImage();
            const auto row = navigation->visualItemRect(navigation->currentItem());
            const qreal scale = image.devicePixelRatio();
            auto pixel = [&](int x, int y) { return image.pixelColor(qRound(x * scale), qRound(y * scale)); };
            QCOMPARE(pixel(row.right() - 12, row.center().y()), background);
            QCOMPARE(pixel(row.left() + 6, row.center().y()), foreground);
            // The frame uses the same foreground and stays distinct from the inset marker.
            if (navigation->hasFocus()) QCOMPARE(pixel(row.center().x(), row.top() + 2), foreground);
            capture(mode == CTThemeMode::Dark ? QStringLiteral("navigation-dark-focus-900")
                                              : QStringLiteral("navigation-light-focus-900"), m_window.get());
        }
        CTTheme::apply(CTThemeMode::Light);
    }

    void compactNavigationKeepsPageAndSearchDraft()
    {
        AppState::shared().switchToTopLevel(Page::Search);
        auto* stack = m_window->findChild<QStackedWidget*>();
        auto* page = stack->currentWidget();
        auto* edit = page->findChild<QLineEdit*>();
        auto* search = m_window->findChild<QPushButton*>(QStringLiteral("ctGlobalSearch"));
        auto* sidebar = m_window->findChild<QWidget*>(QStringLiteral("ctSidebar"));
        auto* menu = m_window->findChild<QPushButton*>(QStringLiteral("ctNavigationMenu"));
        auto* more = m_window->findChild<QPushButton*>(QStringLiteral("ctPlayerMore"));
        auto* bar = m_window->findChild<QWidget*>(QStringLiteral("ctPlayerBar"));
        QVERIFY(edit && search && sidebar && menu && more && bar);
        edit->setText(QStringLiteral("未提交的测试草稿"));
        const bool offscreen = QGuiApplication::platformName() == QStringLiteral("offscreen");
        const int frameWidth = m_window->frameGeometry().width() - m_window->width();
        const int screenWidth = m_window->screen()->availableGeometry().width() - frameWidth;
        for (auto width : {1440, 1200, 900, 720, 640, 500}) {
            // Native window managers can clamp a window to the size of the test desktop.
            if (!offscreen && width > screenWidth) continue;
            m_window->resize(width, 560);
            QTest::qWait(15);
            QCOMPARE(m_window->width(), width);
            QCOMPARE(stack->currentWidget(), page);
            QCOMPARE(edit->text(), QStringLiteral("未提交的测试草稿"));
            QCOMPARE(sidebar->isVisible(), width >= 650);
            QCOMPARE(menu->isVisible(), width < 820);
            QVERIFY(!search->isVisible());
            QVERIFY(more->isVisible());
            for (auto* button : bar->findChildren<QPushButton*>()) {
                if (button->isVisible())
                    QVERIFY2(bar->rect().contains(QRect(button->mapTo(bar, QPoint()), button->size())), qPrintable(button->toolTip()));
            }
            if (width <= 640) {
                auto* panel = page->findChild<QFrame*>(QStringLiteral("ctAssistPanel"));
                QVERIFY(panel && panel->isVisible());
                QCOMPARE(panel->accessibleName(), QStringLiteral("搜索建议"));
                capture(QStringLiteral("search-%1").arg(width), m_window.get());
            }
        }
        edit->setFocus();
        QTest::keyClick(edit, Qt::Key_A, Qt::ControlModifier);
        QTest::keyClick(edit, Qt::Key_Backspace);
        QVERIFY(edit->text().isEmpty());

        QFont larger = QApplication::font();
        if (larger.pointSizeF() > 0) larger.setPointSizeF(larger.pointSizeF() * 1.5);
        else larger.setPixelSize(qRound(larger.pixelSize() * 1.5));
        const QFont original = QApplication::font();
        QApplication::setFont(larger);
        QTest::qWait(15);
        auto* play = m_window->findChild<QPushButton*>(QStringLiteral("ctPrimaryPlay"));
        QVERIFY(bar->rect().contains(QRect(play->mapTo(bar, QPoint()), play->size())));
        QApplication::setFont(original);
        m_window->resize(900, 560);
    }

    void queueConfirmationActivationAndFocusUseEntryIdentity()
    {
        auto& app = AppState::shared();
        auto& player = PlayerController::shared();
        player.clearQueue();
        m_window->resize(500, 560);
        m_window->activateWindow();
        auto* overlay = m_window->findChild<QWidget*>(QStringLiteral("ctQueueOverlay"));
        auto* list = overlay->findChild<QListWidget*>(QStringLiteral("ctQueueTracks"));
        auto* clear = overlay->findChild<QPushButton*>(QStringLiteral("ctQueueClear"));
        auto* close = overlay->findChild<QPushButton*>(QStringLiteral("ctQueueClose"));
        QVERIFY(list && clear && close);
        app.setShowQueue(true);
        QVERIFY(!clear->isEnabled());
        QVERIFY(!clear->geometry().intersects(close->geometry()));
        auto* locate = overlay->findChild<QPushButton*>(QStringLiteral("ctQueueLocate"));
        QVERIFY(locate && locate->isHidden());
        QCOMPARE(overlay->findChildren<QPushButton*>().size(), 3);

        Song first;
        first.id = QStringLiteral("fixture-a");
        first.title = QStringLiteral("晨港 Morning Harbor");
        first.source = SongSource::Local;
        player.appendToQueue({first});
        QTRY_COMPARE(list->count(), 1);
        clear->click();
        auto* singleConfirmation = overlay->findChild<QMessageBox*>(QStringLiteral("ctConfirmClearQueue"));
        QVERIFY(singleConfirmation);
        QVERIFY(singleConfirmation->text().contains(QStringLiteral("1 首")));
        QTest::keyClick(singleConfirmation, Qt::Key_Return);
        QTRY_VERIFY(!overlay->findChild<QMessageBox*>(QStringLiteral("ctConfirmClearQueue")));
        QCOMPARE(player.queue().items.size(), 1);
        player.clearQueue();

        Song second = first;
        second.id = QStringLiteral("fixture-b");
        Artist artist;
        artist.alias << QStringLiteral("Sky");
        second.artists.append(artist);
        second.album = Album{QStringLiteral("7"), QStringLiteral("初雪"), std::nullopt};
        second.title = QStringLiteral("云影 · A Very Long Song Title");
        player.appendToQueue({first, second, first});
        QTRY_COMPARE(list->count(), 3);
        const auto before = player.queue().items;
        QVERIFY(before.at(0).id != before.at(2).id);
        auto* search = overlay->findChild<QLineEdit*>(QStringLiteral("ctQueueSearch"));
        QVERIFY(search);
        auto* position = overlay->findChild<QLabel*>(QStringLiteral("ctQueueCount"));
        QVERIFY(position);
        QTest::keyClick(close, Qt::Key_F, Qt::ControlModifier);
        if (m_window->isActiveWindow()) QTRY_VERIFY(search->hasFocus());
        search->setText(QStringLiteral(" SKY  雪 云影 "));
        QVERIFY(list->isRowHidden(0) && !list->isRowHidden(1) && list->isRowHidden(2));
        QVERIFY(!clear->isEnabled());
        QCOMPARE(position->text(), QStringLiteral("匹配 1 / 3 首"));
        search->setText(QStringLiteral("morning"));
        QVERIFY(!list->isRowHidden(0) && list->isRowHidden(1) && !list->isRowHidden(2));
        search->setText(QStringLiteral("missing"));
        QVERIFY(list->isHidden());
        QTest::keyClick(search, Qt::Key_Escape);
        QVERIFY(app.showQueue());
        QVERIFY(search->text().isEmpty());
        QVERIFY(!list->isHidden() && clear->isEnabled());
        QCOMPARE(player.queue().items, before);
        auto* accessibleList = QAccessible::queryAccessibleInterface(list);
        QVERIFY(accessibleList);
        QCOMPARE(accessibleList->text(QAccessible::Name), QStringLiteral("播放队列曲目"));
        QVERIFY(accessibleList->childCount() > 0);
        QVERIFY(accessibleList->child(0)->text(QAccessible::Name).contains(first.title));

        list->setFocus();
        list->setCurrentRow(0);
        QTest::keyClick(list, Qt::Key_Down);
        QCOMPARE(list->currentRow(), 1);
        QTest::keyClick(list, Qt::Key_Return);
        QTRY_VERIFY(player.queue().currentItem() && player.queue().currentItem()->id == before.at(1).id);
        QTRY_VERIFY(list->currentItem()->data(Qt::AccessibleTextRole).toString().contains(QStringLiteral("当前曲目")));
        const auto state = player.playbackState().kind;
        const auto current = player.queue().currentItem()->id;
        const double progress = player.currentTime();

        clear->setFocus();
        QTest::keyClick(clear, Qt::Key_Space);
        const QString confirmation = QStringLiteral("ctConfirmClearQueue");
        QTRY_VERIFY(overlay->findChild<QMessageBox*>(confirmation));
        auto* box = overlay->findChild<QMessageBox*>(confirmation);
        QVERIFY(box->isVisible());
        QCOMPARE(box->escapeButton(), box->defaultButton());
        QVERIFY(box->text().contains(QStringLiteral("3 首")));
        QVERIFY(box->text().contains(QStringLiteral("停止播放")));
        capture(QStringLiteral("queue-confirm-500"), box);
        QTest::keyClick(box, Qt::Key_Escape);
        QTRY_VERIFY(!overlay->findChild<QMessageBox*>(QStringLiteral("ctConfirmClearQueue")));
        QVERIFY(app.showQueue());
        QCOMPARE(player.queue().items, before);
        QCOMPARE(player.queue().currentItem()->id, current);
        QCOMPARE(player.playbackState().kind, state);
        QCOMPARE(player.currentTime(), progress);
        if (m_window->isActiveWindow()) QTRY_VERIFY(clear->hasFocus());
        capture(QStringLiteral("queue-500"), m_window.get());

        list->setCurrentRow(2);
        QTest::keyClick(list, Qt::Key_Delete);
        QTRY_COMPARE(list->count(), 2);
        QCOMPARE(player.queue().items.first().id, before.first().id);
        QCOMPARE(player.queue().currentItem()->id, current);

        clear->click();
        box = overlay->findChild<QMessageBox*>(QStringLiteral("ctConfirmClearQueue"));
        QVERIFY(box);
        int queueChanges = 0;
        const auto observer = player.onQueueChanged.subscribe([&queueChanges] { ++queueChanges; });
        for (auto* button : box->buttons()) {
            if (box->buttonRole(button) == QMessageBox::DestructiveRole) {
                button->click();
                break;
            }
        }
        player.onQueueChanged.unsubscribe(observer);
        QCOMPARE(queueChanges, 1);
        QVERIFY(player.queue().items.isEmpty());
        QTRY_VERIFY(!clear->isEnabled());

        player.appendToQueue({first});
        QTRY_COMPARE(list->count(), 1);
        clear->click();
        auto* staleBox = overlay->findChild<QMessageBox*>(confirmation);
        QVERIFY(staleBox);
        player.clearQueue();
        player.appendToQueue({first});
        const auto replacement = player.queue().items;
        for (auto* button : staleBox->buttons()) {
            if (staleBox->buttonRole(button) == QMessageBox::DestructiveRole) {
                button->click();
                break;
            }
        }
        QCOMPARE(player.queue().items, replacement);
        player.clearQueue();
        player.appendToQueue(QList<Song>(120, first));
        QTRY_COMPARE(list->count(), 120);
        QTRY_VERIFY(list->verticalScrollBar()->maximum() > 0);
        list->scrollToBottom();
        QVERIFY(list->visualItemRect(list->item(119)).intersects(list->viewport()->rect()));
        QVERIFY(locate->isVisible());
        const auto entry = player.queue().items.at(76).id;
        const QPersistentModelIndex unchanged(list->model()->index(45, 0));
        QSignalSpy resets(list->model(), &QAbstractItemModel::modelReset);
        QSignalSpy changes(list->model(), &QAbstractItemModel::dataChanged);
        player.jumpTo(entry);
        QTRY_VERIFY(list->item(76)->data(Qt::AccessibleTextRole).toString().contains(QStringLiteral("当前曲目")));
        QVERIFY(unchanged.isValid());
        QCOMPARE(resets.count(), 0);
        for (const auto& change : changes) {
            const int row = change.at(0).value<QModelIndex>().row();
            QVERIFY(row == 0 || row == 76);
        }
        QVERIFY(!list->item(0)->data(Qt::AccessibleTextRole).toString().contains(QStringLiteral("当前曲目")));
        list->scrollToTop();
        search->setText(QStringLiteral("missing"));
        locate->click();
        QVERIFY(search->text().isEmpty());
        QCOMPARE(list->currentRow(), 76);
        QTRY_VERIFY(list->visualItemRect(list->item(76)).intersects(list->viewport()->rect()));
        QCOMPARE(player.queue().currentItem()->id, entry);
        QCOMPARE(position->text(), QStringLiteral("当前 77 / 120 首"));
        capture(QStringLiteral("queue-locate-500"), m_window.get());
        list->scrollToTop();
        app.setShowQueue(false);
        app.setShowQueue(true);
        QTRY_VERIFY(list->visualItemRect(list->item(76)).intersects(list->viewport()->rect()));
        QCOMPARE(list->currentRow(), 76);
        player.clearQueue();
        QTRY_COMPARE(list->count(), 0);

        auto* source = m_window->findChild<QPushButton*>(QStringLiteral("ctPlayerMore"));
        app.setShowQueue(false);
        QVERIFY(!overlay->isVisible());
        source->setFocus();
        app.setShowQueue(true);
        QTRY_VERIFY(overlay->isVisible());
        if (m_window->isActiveWindow()) QTRY_VERIFY(close->hasFocus());
        QTest::keyClick(close, Qt::Key_Escape);
        QVERIFY(!overlay->isVisible());
        if (m_window->isActiveWindow()) QTRY_VERIFY(source->hasFocus());
        m_window->resize(900, 560);
    }

    void overlaysAndPagesFitCompactWindow()
    {
        m_window->resize(900, 560);
        for (Page page : {Page::Discover, Page::Settings, Page::MyMusic, Page::Liked, Page::Local,
                 Page::Recent, Page::Messages, Page::Profile, Page::TopList, Page::Radio, Page::PersonalFM}) {
            AppState::shared().switchToTopLevel(page);
            QTest::qWait(20);
            QCOMPARE(m_window->size(), QSize(900, 560));
            capture(QStringLiteral("page-%1-900").arg(static_cast<int>(page)), m_window.get());
        }
        AppState::shared().setIsNowPlayingExpanded(true);
        QTest::qWait(20);
        auto* overlay = m_window->findChild<QWidget*>(QStringLiteral("ctNowPlayingOverlay"));
        QVERIFY(overlay->isVisible());
        for (auto* slider : overlay->findChildren<QSlider*>()) {
            if (!slider->isVisible()) continue;
            QVERIFY(overlay->rect().contains(QRect(slider->mapTo(overlay, QPoint()), slider->size())));
        }
        capture(QStringLiteral("now-playing-900"), m_window.get());
        AppState::shared().setIsNowPlayingExpanded(false);
        CTTheme::apply(CTThemeMode::Dark);
        AppState::shared().setShowQueue(true);
        QTest::qWait(10);
        capture(QStringLiteral("queue-900"), m_window.get());
        AppState::shared().setShowQueue(false);
        CTTheme::apply(CTThemeMode::Light);
        AppState::shared().setIsLoginPresented(true);
        QTest::qWait(30);
        auto* loginPanel = m_window->findChild<QWidget*>(QStringLiteral("ctLoginPanel"));
        QVERIFY(m_window->rect().contains(QRect(loginPanel->mapTo(m_window.get(), QPoint()), loginPanel->size())));
        capture(QStringLiteral("login-900"), m_window.get());
        QTest::keyClick(m_window.get(), Qt::Key_Escape);
        QVERIFY(!AppState::shared().isLoginPresented());
    }
    void cleanupTestCase()
    {
        ct::detach(HelperProcessManager::shared().stop());
        m_window.reset();
    }
};

QTEST_MAIN(GuiLayoutTests)
#include "tst_gui_layout.moc"

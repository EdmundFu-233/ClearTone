#pragma once

#include <QListWidget>
#include <QPushButton>

#include "Core/Async.h"
#include "Core/Models/MusicModels.h"
#include "DesignSystem/CTTheme.h"

#include <QFrame>
#include <QHash>
#include <QLabel>
#include <QList>
#include <QPixmap>
#include <QPointer>
#include <QPushButton>
#include <QSet>
#include <QString>
#include <QWidget>

#include <functional>
#include <memory>

class QListWidget;
class QListWidgetItem;
class QVBoxLayout;
class QScrollArea;

namespace ct {

namespace ui {

// 按当前宽度自动省略的 QLabel。普通 QLabel 宽度不足时会直接把文字裁掉，
// 中文长标题尤其明显；卡片、列表、播放条统一用它。
class ElidedLabel : public QLabel {
    Q_OBJECT

public:
    explicit ElidedLabel(const QString& text = QString(), QWidget* parent = nullptr);

    void setFullText(const QString& text);
    QString fullText() const { return m_fullText; }

    void setText(const QString& text) { setFullText(text); }

    QSize sizeHint() const override;
    QSize minimumSizeHint() const override;

protected:
    void resizeEvent(QResizeEvent* event) override;
    void changeEvent(QEvent* event) override;

private:
    void updateElided();

    QString m_fullText;
};

QLabel* titleLabel(const QString& text, double size = CTTypography::Body, bool bold = false);
QLabel* secondaryLabel(const QString& text);
ElidedLabel* titleElidedLabel(const QString& text, double size = CTTypography::Body,
    bool bold = false);
ElidedLabel* secondaryElidedLabel(const QString& text);
QWidget* detailHeader(const std::optional<QString>& coverURL, QWidget* info);
QWidget* cardGrid(const QList<QWidget*>& cards);
QWidget* headerRow(const QString& title, QWidget* trailing = nullptr);
QPushButton* linkButton(const QString& text, std::function<void()> action);
QPushButton* accentButton(const QString& text);
QPushButton* ghostButton(const QString& text);
QWidget* statusPanel(const QString& text, bool showSpinner = true);
QWidget* errorPanel(const QString& message, std::function<void()> retry);
// 空状态：标题说明现状，message 给出一句说明或下一步，按钮可省略。
QWidget* emptyState(const QString& title, const QString& message = QString(),
    const QString& actionText = QString(), std::function<void()> action = {});
// 需要登录才能看的页面共用；按钮打开登录面板。
QWidget* loginRequired(const QString& title, const QString& message);
QFrame* separator();
QScrollArea* scrollWrapper(QWidget* content);

class CardButton : public QFrame {
    Q_OBJECT

public:
    explicit CardButton(QWidget* parent = nullptr);
    std::function<void()> onClicked;
    void activate();
    void setHighlighted(bool highlighted);

protected:
    void keyPressEvent(QKeyEvent* event) override;
    void mouseReleaseEvent(QMouseEvent* event) override;
};

class ActionListWidget : public QListWidget {
    Q_OBJECT

public:
    explicit ActionListWidget(QWidget* parent = nullptr);

signals:
    void rowInvoked(QListWidgetItem* item);

protected:
    void keyPressEvent(QKeyEvent* event) override;
};

QWidget* playlistCard(const Playlist& playlist, std::function<void(const Playlist&)> onClick, double width = 160);
QWidget* albumCard(const Album& album, std::function<void(const Album&)> onClick, double width = 160);
QWidget* artistCard(const Artist& artist, std::function<void(const Artist&)> onClick, double width = 140);

} // namespace ui

// 可复用歌曲列表：双击播放、喜欢状态、正在播放标记、右键菜单。
class SongListView : public QWidget {
    Q_OBJECT

public:
    explicit SongListView(QWidget* parent = nullptr);
    ~SongListView() override;

    void setSongs(const QList<Song>& songs);
    const QList<Song>& songs() const { return m_songs; }
    void setShowIndex(bool showIndex);
    void setRowHeight(int height);
    int contentHeight() const;
    void setEmptyText(const QString& text);
    QListWidget* listWidget() const { return m_list; }

    bool showIndex() const { return m_showIndex; }
    int rowHeight() const;
    const QString& emptyText() const { return m_emptyText; }
    QPixmap coverPixmapFor(const QString& url);

protected:
    void hideEvent(QHideEvent* event) override;
    void changeEvent(QEvent* event) override;

private:
    static Task<void> fetchCoverAsync(QPointer<SongListView> self, QString url, quint64 generation,
        CancellationToken token);
    void appendItem(int index);
    void rebuild();
    void refreshDynamic();
    void showContextMenu(const QPoint& position);
    void activateRow(int row);

    ui::ActionListWidget* m_list = nullptr;
    QList<Song> m_songs;
    bool m_showIndex = true;
    int m_rowHeight = 64;
    QString m_emptyText;
    QHash<QString, QPixmap> m_rowPixmaps;
    QSet<QString> m_inFlightCovers;
    quint64 m_coverGeneration = 0;
    std::shared_ptr<CancellationTokenSource> m_coverCts;
    int m_appObserver = 0;
    int m_stateObserver = 0;
    int m_songObserver = 0;
    std::optional<Song> m_lastCurrentSong;
};

} // namespace ct

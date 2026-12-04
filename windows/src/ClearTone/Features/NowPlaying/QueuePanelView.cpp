#include "Features/NowPlaying/QueuePanelView.h"

#include "App/AppState.h"
#include "DesignSystem/CTTheme.h"
#include "DesignSystem/CoverImageLoader.h"
#include "DesignSystem/L10n.h"
#include "DesignSystem/SmoothText.h"
#include "DesignSystem/SmoothNavigationDelegate.h"
#include "Features/Shared/PageFactory.h"
#include "Features/Shared/UIComponents.h"
#include "Playback/PlayerController.h"

#include <QEvent>
#include <QFrame>
#include <QHBoxLayout>
#include <QHideEvent>
#include <QLabel>
#include <QKeyEvent>
#include <QListWidget>
#include <QMenu>
#include <QMetaObject>
#include <QMessageBox>
#include <QMouseEvent>
#include <QPainter>
#include <QPainterPath>
#include <QPushButton>
#include <QScrollBar>

#include <algorithm>
#include <QStyledItemDelegate>
#include <QVBoxLayout>

namespace ct {

namespace {

constexpr int queueCoverDecodeWidth = 64;
constexpr int maxCachedQueuePixmaps = 48;

QPushButton* makeGlyphButton(const QString& glyph, const QString& tip, QWidget* parent, double size)
{
    auto* button = new QPushButton(glyph, parent);
    button->setFlat(true);
    button->setCursor(Qt::PointingHandCursor);
    button->setToolTip(tip);
    button->setAccessibleName(tip);
    button->setFixedSize(28, 28);
    button->setStyleSheet(QStringLiteral(
        "QPushButton { background: transparent; border: none; color: %1; font-size: %2px;"
        " font-family: 'lucide'; }"
        "QPushButton:hover { background: %3; border-radius: 6px; }"
        "QPushButton:focus { border: 2px solid %4; border-radius: 6px; }")
                              .arg(CTColors::textPrimary().name())
                              .arg(size)
                              .arg(CTColors::overlay().name(), CTColors::focus().name()));
    return button;
}

QRect removeButtonRect(const QRect& rowRect)
{
    const int margin = static_cast<int>(CTSpacing::Sm);
    return QRect(rowRect.right() - margin - 28 + 1,
        rowRect.top() + (rowRect.height() - 28) / 2, 28, 28);
}

class QueueList final : public ui::ActionListWidget {
public:
    using ActionListWidget::ActionListWidget;

protected:
    void keyPressEvent(QKeyEvent* event) override
    {
        if (event->key() == Qt::Key_Delete && event->modifiers() == Qt::NoModifier && currentItem()) {
            event->accept();
            if (!event->isAutoRepeat())
                PlayerController::shared().removeFromQueue(currentItem()->data(Qt::UserRole).toUuid());
            return;
        }
        ActionListWidget::keyPressEvent(event);
    }

    void mouseDoubleClickEvent(QMouseEvent* event) override
    {
        const auto index = indexAt(event->position().toPoint());
        if (index.isValid() && removeButtonRect(visualRect(index)).contains(event->position().toPoint())) {
            m_ignoreRelease = true;
            event->accept();
            return;
        }
        ActionListWidget::mouseDoubleClickEvent(event);
    }

    void mouseReleaseEvent(QMouseEvent* event) override
    {
        if (m_ignoreRelease) {
            m_ignoreRelease = false;
            event->accept();
            return;
        }
        ActionListWidget::mouseReleaseEvent(event);
    }

private:
    bool m_ignoreRelease = false;
};

class QueueRowDelegate final : public QStyledItemDelegate {
public:
    explicit QueueRowDelegate(QueuePanelView* view)
        : QStyledItemDelegate(view)
        , m_view(view)
    {
    }

    void paint(QPainter* painter, const QStyleOptionViewItem& option,
        const QModelIndex& index) const override
    {
        const QList<QueueItem>& items = PlayerController::shared().queue().items;
        const int row = index.row();
        if (row < 0 || row >= items.size()) return;
        const QueueItem& item = items.at(row);
        if (item.id != index.data(Qt::UserRole).toUuid()) return;
        const QueueItem* current = PlayerController::shared().queue().currentItem();
        const bool isCurrent = current != nullptr && current->id == item.id;

        painter->save();
        painter->setRenderHint(QPainter::Antialiasing, true);
        painter->setRenderHint(QPainter::TextAntialiasing, true);

        const QRect rowRect = option.rect;
        ui::paintListRow(painter, option);

        const int spacing = static_cast<int>(CTSpacing::Sm);
        int left = rowRect.left() + spacing + 4;
        if (isCurrent) {
            painter->setFont(option.font);
            painter->setPen(ui::rowTextColor(option, CTColors::accent()));
            painter->drawText(QRect(left, rowRect.top(), 18, rowRect.height()), Qt::AlignCenter, QStringLiteral("▶"));
        }
        left += 22;
        const int coverSide = 36;
        const QRectF coverRect(left, rowRect.top() + (rowRect.height() - coverSide) / 2.0,
            coverSide, coverSide);
        left += coverSide + spacing;

        {
            painter->save();
            QPainterPath clip;
            clip.addRoundedRect(coverRect, CTRadius::Small, CTRadius::Small);
            painter->setClipPath(clip);
            painter->fillRect(coverRect, QColor(128, 128, 128, 0x33));
            const QPixmap pixmap = m_view->coverPixmapFor(item.song.coverURL.value_or(QString()));
            if (!pixmap.isNull() && !pixmap.size().isEmpty()) {
                const QSizeF target = coverRect.size();
                const QSizeF source = pixmap.size();
                const double scale = qMax(target.width() / source.width(),
                    target.height() / source.height());
                const QSizeF scaled = source * scale;
                const QRectF sourceRect(
                    QPointF((scaled.width() - target.width()) / scale / 2.0,
                        (scaled.height() - target.height()) / scale / 2.0),
                    QSizeF(target.width() / scale, target.height() / scale));
                painter->drawPixmap(coverRect, pixmap, sourceRect);
            } else {
                painter->setPen(ui::rowTextColor(option, CTColors::textSecondary()));
                painter->setFont(option.font);
                painter->drawText(coverRect, Qt::AlignCenter, QStringLiteral("♪"));
            }
            painter->restore();
        }

        const QRect removeRect = removeButtonRect(rowRect);
        {
            QFont iconFont(QStringLiteral("lucide"));
            iconFont.setPixelSize(12);
            painter->setFont(iconFont);
            painter->setPen(ui::rowTextColor(option, CTColors::textSecondary()));
            painter->drawText(removeRect, Qt::AlignCenter, QStringLiteral("\uE1B1"));
        }

        const QFontMetrics metrics(option.font);
        const QString durationText = CTFormatting::time(item.song.duration);
        const int durationWidth = qMax(38, metrics.horizontalAdvance(durationText) + 4);
        const QRect durationRect(removeRect.left() - spacing - durationWidth, rowRect.top(),
            durationWidth, rowRect.height());
        ui::drawSmoothText(painter, durationRect, durationText, option.font,
            ui::rowTextColor(option, CTColors::textSecondary()), Qt::AlignRight | Qt::AlignVCenter);

        const int textWidth = qMax(0, durationRect.left() - spacing - left);
        if (textWidth > 0) {
            QFont titleFont = option.font;
            titleFont.setWeight(isCurrent ? QFont::DemiBold : QFont::Normal);
            const QFontMetrics titleMetrics(titleFont);
            const int totalHeight = titleMetrics.height() + 2 + metrics.height();
            const int textTop = rowRect.top() + (rowRect.height() - totalHeight) / 2;

            ui::drawSmoothText(painter, QRect(left, textTop, textWidth, titleMetrics.height()),
                titleMetrics.elidedText(item.song.title, Qt::ElideRight, textWidth), titleFont,
                ui::rowTextColor(option, isCurrent ? CTColors::accent() : CTColors::textPrimary()),
                Qt::AlignLeft | Qt::AlignVCenter);

            ui::drawSmoothText(painter,
                QRect(left, textTop + titleMetrics.height() + 2, textWidth, metrics.height()),
                metrics.elidedText(item.song.artistNames(), Qt::ElideRight, textWidth), option.font,
                ui::rowTextColor(option, CTColors::textSecondary()), Qt::AlignLeft | Qt::AlignVCenter);
        }

        painter->restore();
    }

    bool editorEvent(QEvent* event, QAbstractItemModel* model,
        const QStyleOptionViewItem& option, const QModelIndex& index) override
    {
        if (event->type() == QEvent::MouseButtonRelease) {
            auto* mouse = static_cast<QMouseEvent*>(event);
            if (mouse->button() == Qt::LeftButton
                && removeButtonRect(option.rect).contains(mouse->position().toPoint())) {
                const QUuid id = index.data(Qt::UserRole).toUuid();
                if (!id.isNull()) PlayerController::shared().removeFromQueue(id);
                return true;
            }
        }
        return QStyledItemDelegate::editorEvent(event, model, option, index);
    }

private:
    QueuePanelView* m_view = nullptr;
};

} // namespace

QueuePanelView::QueuePanelView(QWidget* parent)
    : QWidget(parent)
    , m_coverCts(std::make_shared<CancellationTokenSource>())
{
    setObjectName(QStringLiteral("ctQueuePanelView"));
    setStyleSheet(QStringLiteral("QWidget#ctQueuePanelView { background: transparent; }"));

    auto* root = new QVBoxLayout(this);
    root->setContentsMargins(0, 0, 0, 0);
    root->setSpacing(0);

    auto* header = new QWidget(this);
    auto* headerLayout = new QHBoxLayout(header);
    headerLayout->setContentsMargins(CTSpacing::Lg, CTSpacing::Sm, CTSpacing::Lg, CTSpacing::Sm);
    auto* heading = new QVBoxLayout();
    heading->setSpacing(2);
    heading->addWidget(ui::titleLabel(L10n::Common::Queue, 16, true));
    m_countText = ui::secondaryLabel(QString());
    heading->addWidget(m_countText);
    headerLayout->addLayout(heading);
    headerLayout->addStretch(1);
    m_clear = ui::ghostButton(QStringLiteral("清空…"));
    m_clear->setAccessibleName(QStringLiteral("清空队列"));
    m_clear->setObjectName(QStringLiteral("ctQueueClear"));
    connect(m_clear, &QPushButton::clicked, this, &QueuePanelView::confirmClear);
    headerLayout->addWidget(m_clear);
    auto* close = makeGlyphButton(QStringLiteral("\uE1B1"), QStringLiteral("关闭队列"), header, 14);
    close->setObjectName(QStringLiteral("ctQueueClose"));
    connect(close, &QPushButton::clicked, this, [] { AppState::shared().setShowQueue(false); });
    headerLayout->addWidget(close);
    setFocusProxy(close);
    root->addWidget(header);

    auto* body = new QWidget(this);
    auto* bodyLayout = new QVBoxLayout(body);
    bodyLayout->setContentsMargins(0, 0, 0, 0);
    bodyLayout->setSpacing(0);

    m_list = new QueueList(body);
    m_list->setAccessibleName(QStringLiteral("播放队列曲目"));
    m_list->setObjectName(QStringLiteral("ctQueueTracks"));
    m_list->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    m_list->setFrameShape(QFrame::NoFrame);
    m_list->setUniformItemSizes(true);
    m_list->setSelectionMode(QAbstractItemView::SingleSelection);
    m_list->setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
    m_list->setContextMenuPolicy(Qt::CustomContextMenu);
    m_list->setItemDelegate(new QueueRowDelegate(this));
    m_list->setStyleSheet(QStringLiteral("QListWidget { background: transparent; border: none; }"
                                         "QListWidget::item { border: none; }"));
    connect(static_cast<QueueList*>(m_list), &QueueList::rowInvoked, this,
        [this](QListWidgetItem* item) { activateRow(m_list->row(item)); });
    connect(m_list, &QListWidget::customContextMenuRequested, this,
        [this](const QPoint& position) { showContextMenu(position); });
    connect(m_list, &QListWidget::currentItemChanged, this, [this](QListWidgetItem* item) {
        if (item) m_selectedID = item->data(Qt::UserRole).toUuid();
    });
    bodyLayout->addWidget(m_list);

    m_emptyText = ui::secondaryLabel(QStringLiteral("队列为空"));
    m_emptyText->setAlignment(Qt::AlignCenter);
    bodyLayout->addWidget(m_emptyText, 1, Qt::AlignCenter);
    root->addWidget(body, 1);

    m_queueObserver = PlayerController::shared().onQueueChanged.subscribe(
        [this] { scheduleRefresh(true); });
    m_songObserver = PlayerController::shared().onSongChanged.subscribe(
        [this] { scheduleRefresh(false); });
}

QueuePanelView::~QueuePanelView()
{
    if (m_coverCts) m_coverCts->cancel();
    PlayerController::shared().onQueueChanged.unsubscribe(m_queueObserver);
    PlayerController::shared().onSongChanged.unsubscribe(m_songObserver);
}

void QueuePanelView::showEvent(QShowEvent* event)
{
    QWidget::showEvent(event);
    if (m_dirtyWhileHidden) {
        refresh();
    } else {
        refreshRowStates();
    }
}

void QueuePanelView::hideEvent(QHideEvent* event)
{
    QWidget::hideEvent(event);
    if (m_coverCts) m_coverCts->cancel();
    m_coverCts = std::make_shared<CancellationTokenSource>();
    ++m_coverGeneration;
    m_inFlightCovers.clear();
    m_rowPixmaps.clear();
    m_list->clear();
    m_dirtyWhileHidden = true;
}

QPixmap QueuePanelView::coverPixmapFor(const QString& url)
{
    if (url.isEmpty()) return QPixmap();
    if (const auto found = m_rowPixmaps.constFind(url); found != m_rowPixmaps.constEnd()) {
        return *found;
    }
    if (const auto cached = CoverImageLoader::shared().peekMemory(url, queueCoverDecodeWidth)) {
        if (m_rowPixmaps.size() >= maxCachedQueuePixmaps) m_rowPixmaps.clear();
        QPixmap pixmap = QPixmap::fromImage(*cached);
        m_rowPixmaps.insert(url, pixmap);
        return pixmap;
    }
    if (!m_inFlightCovers.contains(url)) {
        m_inFlightCovers.insert(url);
        if (!m_coverCts) m_coverCts = std::make_shared<CancellationTokenSource>();
        detach(fetchCoverAsync(
            QPointer<QueuePanelView>(this), url, m_coverGeneration, m_coverCts->token()));
    }
    return QPixmap();
}

Task<void> QueuePanelView::fetchCoverAsync(
    QPointer<QueuePanelView> self, QString url, quint64 generation, CancellationToken token)
{
    const auto image = co_await CoverImageLoader::shared().load(url, queueCoverDecodeWidth, token);
    if (!self || generation != self->m_coverGeneration) co_return;
    self->m_inFlightCovers.remove(url);
    if (!image) co_return;
    if (self->m_rowPixmaps.size() >= maxCachedQueuePixmaps) self->m_rowPixmaps.clear();
    self->m_rowPixmaps.insert(url, QPixmap::fromImage(*image));
    if (self->m_list && self->m_list->viewport()) {
        self->m_list->viewport()->update();
    }
}

void QueuePanelView::scheduleRefresh(bool structureChanged)
{
    m_pendingStructureRefresh |= structureChanged;
    if (!isVisible()) {
        if (structureChanged) m_dirtyWhileHidden = true;
        return;
    }
    if (m_refreshScheduled) return;
    m_refreshScheduled = true;
    QMetaObject::invokeMethod(
        this,
        [this] {
            m_refreshScheduled = false;
            const bool rebuildAll = m_pendingStructureRefresh || m_dirtyWhileHidden;
            m_pendingStructureRefresh = false;
            if (!isVisible()) {
                if (rebuildAll) m_dirtyWhileHidden = true;
                return;
            }
            if (rebuildAll) {
                refresh();
            } else {
                refreshRowStates();
            }
        },
        Qt::QueuedConnection);
}

int QueuePanelView::rowHeight() const
{
    return qMax(52, 2 * m_list->fontMetrics().height() + 14);
}

void QueuePanelView::changeEvent(QEvent* event)
{
    QWidget::changeEvent(event);
    if (event->type() == QEvent::FontChange && m_list) {
        for (int i = 0; i < m_list->count(); ++i) m_list->item(i)->setSizeHint(QSize(0, rowHeight()));
    }
}

void QueuePanelView::confirmClear()
{
    auto& player = PlayerController::shared();
    if (player.queue().items.isEmpty()) return;
    auto* box = new QMessageBox(QMessageBox::Warning, QStringLiteral("清空播放队列？"),
        QStringLiteral("将移除队列中的 %1 首歌曲，并停止播放。").arg(player.queue().items.size()),
        QMessageBox::NoButton, this);
    box->setObjectName(QStringLiteral("ctConfirmClearQueue"));
    box->setAttribute(Qt::WA_DeleteOnClose);
    box->setWindowModality(Qt::WindowModal);
    auto* cancel = box->addButton(QStringLiteral("取消"), QMessageBox::RejectRole);
    auto* clear = box->addButton(QStringLiteral("清空队列"), QMessageBox::DestructiveRole);
    box->setDefaultButton(cancel);
    box->setEscapeButton(cancel);
    connect(box, &QMessageBox::finished, this, [this, box, clear] {
        if (box->clickedButton() == clear && !PlayerController::shared().queue().items.isEmpty()) {
            PlayerController::shared().clearQueue();
        }
        QMetaObject::invokeMethod(this, [this] {
            if (isVisible()) {
                if (m_clear->isEnabled()) m_clear->setFocus();
                else setFocus();
            }
        }, Qt::QueuedConnection);
    });
    box->open();
}

void QueuePanelView::refresh()
{
    m_dirtyWhileHidden = false;
    const auto& queue = PlayerController::shared().queue();
    const auto& items = queue.items;
    m_countText->setText(QStringLiteral("%1 首").arg(items.size()));
    m_clear->setEnabled(!items.isEmpty());
    m_emptyText->setVisible(items.isEmpty());
    const bool hadFocus = m_list->hasFocus();
    m_list->setVisible(!items.isEmpty());

    const int previousRow = m_list->currentRow();
    const int previousScroll = m_list->verticalScrollBar()->value();
    const QUuid selectedID = m_selectedID;
    m_list->clear();
    QListWidgetItem* selected = nullptr;
    QListWidgetItem* playing = nullptr;
    for (const auto& item : items) {
        auto* row = new QListWidgetItem(m_list);
        row->setSizeHint(QSize(0, rowHeight()));
        row->setData(Qt::UserRole, item.id);
        row->setText(QStringLiteral("%1 — %2").arg(item.song.title, item.song.artistNames()));
        if (item.id == selectedID) selected = row;
        if (queue.currentItem() && item.id == queue.currentItem()->id) playing = row;
    }
    if (selected) m_list->setCurrentItem(selected);
    else if (hadFocus && !items.isEmpty()) m_list->setCurrentRow(qBound(0, previousRow, m_list->count() - 1));
    else if (playing) m_list->setCurrentItem(playing);
    if (hadFocus && items.isEmpty()) setFocus();
    if (previousRow >= 0) m_list->verticalScrollBar()->setValue(previousScroll);
    refreshRowStates();
}

void QueuePanelView::refreshRowStates()
{
    const auto& queue = PlayerController::shared().queue();
    if (m_list->count() != queue.items.size()) {
        refresh();
        return;
    }
    for (int i = 0; i < m_list->count(); ++i) {
        auto* row = m_list->item(i);
        const auto& item = queue.items.at(i);
        QStringList status;
        if (queue.currentItem() && item.id == queue.currentItem()->id) status << QStringLiteral("当前曲目");
        if (!item.song.isPlayable) status << item.song.unavailableReason.value_or(QStringLiteral("不可播放"));
        const QString description = status.join(QStringLiteral("，"));
        const QString name = description.isEmpty() ? row->text() : row->text() + QStringLiteral(" · ") + description;
        row->setData(Qt::AccessibleTextRole, name);
        row->setData(Qt::AccessibleDescriptionRole, description);
        row->setToolTip(name);
    }
    m_list->viewport()->update();
}

void QueuePanelView::activateRow(int row)
{
    const auto* item = m_list->item(row);
    if (!item) return;
    const auto& items = PlayerController::shared().queue().items;
    const auto id = item->data(Qt::UserRole).toUuid();
    const auto match = std::find_if(items.begin(), items.end(), [id](const QueueItem& entry) { return entry.id == id; });
    if (match != items.end() && match->song.isPlayable) PlayerController::shared().jumpTo(id);
}

void QueuePanelView::showContextMenu(const QPoint& position)
{
    QListWidgetItem* item = m_list->itemAt(position);
    if (item == nullptr) return;
    const QUuid id = item->data(Qt::UserRole).toUuid();
    const auto& items = PlayerController::shared().queue().items;
    const auto entry = std::find_if(items.begin(), items.end(), [id](const QueueItem& row) { return row.id == id; });
    if (entry == items.end()) return;

    QMenu menu(this);
    menu.addAction(QStringLiteral("立即播放"), [id] {
        PlayerController::shared().jumpTo(id);
    })->setEnabled(entry->song.isPlayable);
    menu.addAction(QStringLiteral("上移"), [this, id] { moveItem(id, -1); })->setEnabled(entry != items.begin());
    menu.addAction(QStringLiteral("下移"), [this, id] { moveItem(id, 1); })->setEnabled(entry + 1 != items.end());
    menu.addAction(QStringLiteral("从队列移除"), [id] { PlayerController::shared().removeFromQueue(id); });
    menu.exec(m_list->viewport()->mapToGlobal(position));
}

void QueuePanelView::moveItem(const QUuid& id, int delta)
{
    const auto& items = PlayerController::shared().queue().items;
    const auto entry = std::find_if(items.begin(), items.end(), [id](const QueueItem& row) { return row.id == id; });
    if (entry == items.end()) return;
    const int row = static_cast<int>(entry - items.begin());
    const int target = row + delta;
    if (target >= 0 && target < items.size()) PlayerController::shared().moveQueueItems(row, target);
}

CT_REGISTER_OVERLAY(OverlayKind::Queue, QueuePanelView);

} // namespace ct

#pragma once

#include "Core/Async.h"

#include <QHash>
#include <QUuid>
#include <QPixmap>
#include <QPointer>
#include <QSet>
#include <QWidget>

#include <memory>

class QHideEvent;
class QLabel;
class QLineEdit;
class QListWidget;
class QPushButton;

namespace ct {

class QueuePanelView : public QWidget {
    Q_OBJECT

public:
    explicit QueuePanelView(QWidget* parent = nullptr);
    ~QueuePanelView() override;

    QPixmap coverPixmapFor(const QString& url);

protected:
    void showEvent(QShowEvent* event) override;
    void hideEvent(QHideEvent* event) override;
    void changeEvent(QEvent* event) override;

private:
    static Task<void> fetchCoverAsync(QPointer<QueuePanelView> self, QString url,
        quint64 generation, CancellationToken token);
    void scheduleRefresh(bool structureChanged);
    void refresh();
    void filterRows();
    void locateCurrent();
    void updatePosition();
    void activateRow(int row);
    void showContextMenu(const QPoint& position);
    void moveItem(const QUuid& id, int delta);
    void confirmClear();
    void refreshRowStates();
    void updateRowState(int index);
    quint64 m_entriesRevision = 0;
    int m_playingRow = -1;
    int rowHeight() const;

    QLineEdit* m_search = nullptr;
    QLabel* m_countText = nullptr;
    QListWidget* m_list = nullptr;
    QPushButton* m_locate = nullptr;
    QPushButton* m_clear = nullptr;
    QLabel* m_emptyText = nullptr;
    bool m_refreshScheduled = false;
    bool m_pendingStructureRefresh = false;
    bool m_dirtyWhileHidden = true;
    QUuid m_selectedID;
    QHash<QString, QPixmap> m_rowPixmaps;
    QSet<QString> m_inFlightCovers;
    quint64 m_coverGeneration = 0;
    std::shared_ptr<CancellationTokenSource> m_coverCts;
    int m_queueObserver = 0;
    int m_songObserver = 0;
};

} // namespace ct

#pragma once

#include <QPalette>
#include <QStyledItemDelegate>

class QPainter;

namespace ct::ui {

QPalette::ColorGroup rowColorGroup(const QStyleOptionViewItem& option);
QColor rowTextColor(const QStyleOptionViewItem& option, const QColor& normal);
void paintListRow(QPainter* painter, const QStyleOptionViewItem& option);


class SmoothNavigationDelegate : public QStyledItemDelegate {
public:
    using QStyledItemDelegate::QStyledItemDelegate;
    void paint(QPainter* painter, const QStyleOptionViewItem& option,
        const QModelIndex& index) const override;
};

} // namespace ct::ui

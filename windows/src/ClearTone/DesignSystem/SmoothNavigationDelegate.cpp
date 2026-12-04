#include "DesignSystem/SmoothNavigationDelegate.h"

#include "DesignSystem/CTTheme.h"
#include "DesignSystem/SmoothText.h"

#include <QIcon>
#include <QPainter>
#include <QStyleOptionViewItem>
#include <QWidget>

namespace ct::ui {

QPalette::ColorGroup rowColorGroup(const QStyleOptionViewItem& option)
{
    if (!option.state.testFlag(QStyle::State_Enabled)) return QPalette::Disabled;
    return option.state.testFlag(QStyle::State_Active) ? QPalette::Active : QPalette::Inactive;
}

QColor rowTextColor(const QStyleOptionViewItem& option, const QColor& normal)
{
    return option.state.testFlag(QStyle::State_Selected)
        ? option.palette.color(rowColorGroup(option), QPalette::HighlightedText) : normal;
}

void paintListRow(QPainter* painter, const QStyleOptionViewItem& option)
{
    const bool selected = option.state.testFlag(QStyle::State_Selected);
    const QRect row = option.rect.adjusted(1, 1, -1, -1);
    painter->save();
    if (selected || option.state.testFlag(QStyle::State_MouseOver)) {
        painter->setPen(Qt::NoPen);
        painter->setBrush(selected
                ? option.palette.color(rowColorGroup(option), QPalette::Highlight) : CTColors::overlay());
        painter->drawRoundedRect(row, 6, 6);
    }
    if (selected) {
        const QColor marker = option.palette.color(rowColorGroup(option), QPalette::HighlightedText);
        painter->fillRect(QRect(row.left() + 4, row.center().y() - 8, 3, 16), marker);
    }
    if (option.state.testFlag(QStyle::State_HasFocus)) {
        // The outline follows the keyboard cursor even when it is independent of selection.
        painter->setPen(QPen(rowTextColor(option, CTColors::focus()), 2));
        painter->setBrush(Qt::NoBrush);
        painter->drawRoundedRect(row.adjusted(1, 1, -1, -1), 6, 6);
    }
    painter->restore();
}

void SmoothNavigationDelegate::paint(QPainter* painter, const QStyleOptionViewItem& option,
    const QModelIndex& index) const
{
    QStyleOptionViewItem row(option);
    initStyleOption(&row, index);
    paintListRow(painter, row);

    const bool selected = row.state.testFlag(QStyle::State_Selected);
    const bool compact = row.widget && row.widget->property("ctNavigationRail").toBool();
    QRect textRect = row.rect.adjusted(13, 0, -9, 0);
    if (!row.icon.isNull()) {
        const QSize iconSize = row.decorationSize;
        const int left = compact ? row.rect.center().x() - iconSize.width() / 2 : textRect.left();
        const QRect iconRect(left, row.rect.center().y() - iconSize.height() / 2,
            iconSize.width(), iconSize.height());
        const QIcon::Mode mode = selected ? QIcon::Selected : QIcon::Normal;
        row.icon.paint(painter, iconRect, Qt::AlignCenter, mode);
        textRect.setLeft(iconRect.right() + 9);
    }
    if (compact) return;
    if (selected) row.font.setWeight(QFont::DemiBold);
    const QFontMetrics metrics(row.font);
    drawSmoothText(painter, textRect, metrics.elidedText(row.text, Qt::ElideRight, textRect.width()),
        row.font, rowTextColor(row, row.palette.color(rowColorGroup(row), QPalette::Text)));
}

} // namespace ct::ui

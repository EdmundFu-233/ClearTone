#include "Core/Search/SearchSession.h"

#include "Core/AsyncUtils.h"

#include <QSet>
#include <utility>

namespace ct {

namespace {

std::optional<QString> userMessage(const std::exception& error)
{
    return MusicException::unknown(QString::fromUtf8(error.what())).userFacingMessage();
}

// Keep the first occurrence and the server's order, including on page one.
template<typename T>
void appendUnique(QList<T>& rows, const QList<T>& page)
{
    QSet<QString> seen;
    for (const auto& row : std::as_const(rows)) seen.insert(row.id);
    for (const auto& row : page) {
        if (seen.contains(row.id)) continue;
        seen.insert(row.id);
        rows.append(row);
    }
}

void appendPage(SearchResult& result, const SearchResult& page, SearchType type)
{
    const auto previousCount = result.loadedCount();
    switch (type) {
    case SearchType::Song: appendUnique(result.songs, page.songs); break;
    case SearchType::Artist: appendUnique(result.artists, page.artists); break;
    case SearchType::Album: appendUnique(result.albums, page.albums); break;
    case SearchType::Playlist: appendUnique(result.playlists, page.playlists); break;
    }
    if (page.totalCount > 0) result.totalCount = page.totalCount;
    result.hasMore = page.hasMore && !page.isEmpty();
    result.lastPageWasDuplicate = result.hasMore && result.loadedCount() == previousCount;
}

} // namespace

SearchSession::SearchSession(IMusicProvider* provider) : m_provider(provider) {}

SearchSession::~SearchSession()
{
    *m_alive = false;
    if (m_searchCts) m_searchCts->cancel();
    if (m_loadMoreCts) m_loadMoreCts->cancel();
}

void SearchSession::setDraftQuery(const QString& value)
{
    if (m_draftQuery == value) return;
    m_draftQuery = value;
    notifyChanged();
}

void SearchSession::submit(SearchType type)
{
    const QString query = m_draftQuery.trimmed();
    if (query.isEmpty()) return;
    start(query, type);
}

void SearchSession::retry(SearchType type)
{
    const std::optional<QString> query = m_activeQuery;
    if (!query.has_value()) {
        submit(type);
        return;
    }
    start(*query, m_activeType.value_or(type));
}

void SearchSession::refreshDataContext(SearchType type)
{
    const QString trimmed = m_draftQuery.trimmed();
    if (trimmed.isEmpty()) {
        if (!m_activeQuery.has_value()) return;
        start(*m_activeQuery, m_activeType.value_or(type));
        return;
    }
    submit(type);
}

void SearchSession::start(const QString& query, SearchType type)
{
    m_generation++;
    const int generation = m_generation;
    if (m_searchCts) m_searchCts->cancel();
    m_searchCts = std::make_shared<CancellationTokenSource>();
    const CancellationToken token = m_searchCts->token();
    if (m_loadMoreCts) m_loadMoreCts->cancel();
    m_loadMoreCts = nullptr;
    m_activeQuery = query;
    m_activeType = type;
    m_currentPage = 1;
    m_isLoading = true;
    m_errorMessage.reset();
    m_isLoadingMore = false;
    m_paginationError.reset();
    notifyChanged();
    startOnLoop(searchPageAsync(query, type, 1, generation, token, m_alive));
}

Task<void> SearchSession::searchPageAsync(
    QString query, SearchType type, int page, int generation, CancellationToken ct,
    std::shared_ptr<bool> alive)
{
    if (!*alive) co_return;
    if (m_provider == nullptr) {
        if (generation == m_generation) {
            m_isLoading = false;
            notifyChanged();
        }
        co_return;
    }
    try {
        SearchResult found = co_await m_provider->search(query, type, page, pageSize, ct);
        if (!*alive) co_return;
        if (generation == m_generation && !ct.isCancellationRequested()) {
            appendPage(m_result.emplace(), found, type);
            notifyChanged();
        }
    } catch (const MusicException& error) {
        if (!*alive) co_return;
        if (generation == m_generation && !ct.isCancellationRequested()) {
            m_errorMessage = error.userFacingMessage();
            m_result.reset();
            notifyChanged();
        }
    } catch (const std::exception& error) {
        if (!*alive) co_return;
        if (generation == m_generation && !ct.isCancellationRequested()) {
            m_errorMessage = userMessage(error);
            m_result.reset();
            notifyChanged();
        }
    }
    if (!*alive) co_return;
    if (generation == m_generation) {
        m_isLoading = false;
        notifyChanged();
    }
}

void SearchSession::loadMore()
{
    if (!m_result.has_value() || !m_result->hasMore || m_isLoading || m_isLoadingMore) return;
    if (m_loadMoreCts) return;
    if (!m_activeQuery.has_value() || !m_activeType.has_value()) return;
    const int generation = m_generation;
    const int page = m_currentPage + 1;
    const QString query = *m_activeQuery;
    const SearchType type = *m_activeType;
    m_currentPage = page;
    m_isLoadingMore = true;
    m_paginationError.reset();
    m_loadMoreCts = std::make_shared<CancellationTokenSource>();
    const CancellationToken token = m_loadMoreCts->token();
    notifyChanged();
    startOnLoop(loadMorePageAsync(query, type, page, generation, token, m_alive));
}

Task<void> SearchSession::loadMorePageAsync(
    QString query, SearchType type, int page, int generation, CancellationToken ct,
    std::shared_ptr<bool> alive)
{
    if (!*alive) co_return;
    if (m_provider == nullptr) {
        if (generation == m_generation) {
            m_loadMoreCts = nullptr;
            m_isLoadingMore = false;
            notifyChanged();
        }
        co_return;
    }
    try {
        SearchResult more = co_await m_provider->search(query, type, page, pageSize, ct);
        if (!*alive) co_return;
        if (generation == m_generation && !ct.isCancellationRequested()) {
            appendPage(*m_result, more, type);
            notifyChanged();
        }
    } catch (const MusicException& error) {
        if (!*alive) co_return;
        if (generation == m_generation && !ct.isCancellationRequested()) {
            m_currentPage = page - 1;
            m_paginationError = error.userFacingMessage();
            notifyChanged();
        }
    } catch (const std::exception& error) {
        if (!*alive) co_return;
        if (generation == m_generation && !ct.isCancellationRequested()) {
            m_currentPage = page - 1;
            m_paginationError = userMessage(error);
            notifyChanged();
        }
    }
    if (!*alive) co_return;
    if (generation == m_generation) {
        m_loadMoreCts = nullptr;
        m_isLoadingMore = false;
        notifyChanged();
    }
}

void SearchSession::reset()
{
    m_generation++;
    if (m_searchCts) m_searchCts->cancel();
    m_searchCts = nullptr;
    if (m_loadMoreCts) m_loadMoreCts->cancel();
    m_loadMoreCts = nullptr;
    m_activeQuery.reset();
    m_activeType.reset();
    m_result.reset();
    m_currentPage = 1;
    m_isLoading = false;
    m_isLoadingMore = false;
    m_errorMessage.reset();
    m_paginationError.reset();
    m_draftQuery.clear();
    notifyChanged();
}

void SearchSession::cancelInFlight()
{
    const bool hadInFlightPagination = m_loadMoreCts != nullptr;
    const bool hadInFlightSearch = m_isLoading;
    m_generation++;
    if (m_searchCts) m_searchCts->cancel();
    m_searchCts = nullptr;
    if (m_loadMoreCts) m_loadMoreCts->cancel();
    m_loadMoreCts = nullptr;
    if (hadInFlightSearch) {
        m_activeQuery.reset();
        m_activeType.reset();
        m_result.reset();
        m_currentPage = 1;
        m_errorMessage.reset();
        m_paginationError.reset();
    }
    if (hadInFlightPagination) m_currentPage = qMax(1, m_currentPage - 1);
    m_isLoading = false;
    m_isLoadingMore = false;
    notifyChanged();
}

void SearchSession::notifyChanged()
{
    if (onChanged) onChanged();
}

} // namespace ct

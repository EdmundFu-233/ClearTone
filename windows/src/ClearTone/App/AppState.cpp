#include "App/AppState.h"

#include <QScopeGuard>

#include "Core/ClearToneConstants.h"
#include "Core/Logging/CTLog.h"
#include "Core/Persistence/PersistenceStore.h"
#include "Core/Security/CredentialStore.h"
#include "Playback/PlayerController.h"
#include "Providers/Netease/NeteaseProvider.h"
#include "Providers/Netease/NeteaseSocialProvider.h"

#include <QUuid>

#include <cmath>

namespace ct {

namespace page {

QString displayName(Page page)
{
    switch (page) {
    case Page::Discover:
        return QStringLiteral("发现音乐");
    case Page::Search:
        return QStringLiteral("搜索");
    case Page::TopList:
        return QStringLiteral("排行榜");
    case Page::Radio:
        return QStringLiteral("电台");
    case Page::PersonalFM:
        return QStringLiteral("私人 FM");
    case Page::MyMusic:
        return QStringLiteral("我的音乐");
    case Page::Liked:
        return QStringLiteral("喜欢的音乐");
    case Page::Local:
        return QStringLiteral("本地音乐");
    case Page::Recent:
        return QStringLiteral("最近播放");
    case Page::Messages:
        return QStringLiteral("消息");
    case Page::Profile:
        return QStringLiteral("我的");
    case Page::PlaylistDetail:
        return QStringLiteral("歌单详情");
    case Page::RadioDetail:
        return QStringLiteral("电台详情");
    case Page::AlbumDetail:
        return QStringLiteral("专辑详情");
    case Page::ArtistDetail:
        return QStringLiteral("歌手详情");
    case Page::SongComments:
        return QStringLiteral("歌曲评论");
    case Page::Settings:
        return QStringLiteral("设置");
    }
    return QStringLiteral("设置");
}

QString glyph(Page page)
{
    switch (page) {
    case Page::Discover:
        return QStringLiteral("\uE09F");
    case Page::Search:
        return QStringLiteral("\uE154");
    case Page::TopList:
        return QStringLiteral("\uE2DF");
    case Page::Radio:
        return QStringLiteral("\uE145");
    case Page::PersonalFM:
        return QStringLiteral("\uE0F4");
    case Page::MyMusic:
        return QStringLiteral("\uE105");
    case Page::Liked:
        return QStringLiteral("\uE0F5");
    case Page::Local:
        return QStringLiteral("\uE0DC");
    case Page::Recent:
        return QStringLiteral("\uE1F4");
    case Page::Messages:
        return QStringLiteral("\uE112");
    case Page::Profile:
        return QStringLiteral("\uE46C");
    case Page::PlaylistDetail:
        return QStringLiteral("\uE105");
    case Page::RadioDetail:
        return QStringLiteral("\uE145");
    case Page::AlbumDetail:
        return QStringLiteral("\uE498");
    case Page::ArtistDetail:
        return QStringLiteral("\uE46C");
    case Page::SongComments:
        return QStringLiteral("\uE119");
    case Page::Settings:
        return QStringLiteral("\uE244");
    }
    return QStringLiteral("\uE244");
}

bool isDetail(Page page)
{
    return page == Page::PlaylistDetail || page == Page::RadioDetail || page == Page::AlbumDetail
        || page == Page::ArtistDetail || page == Page::SongComments;
}

QList<Page> sidebarPages()
{
    return {Page::Discover, Page::Search, Page::TopList, Page::Radio, Page::PersonalFM,
        Page::MyMusic, Page::Liked, Page::Local, Page::Recent, Page::Messages};
}

} // namespace page

AppState& AppState::shared()
{
    static AppState* instance = new AppState();
    return *instance;
}

AppState::AppState(IMusicProvider* provider, IMusicSocialProvider* social)
    : m_provider(provider != nullptr ? provider : &NeteaseProvider::shared())
    , m_social(social != nullptr ? social : &NeteaseSocialProvider::shared())
    , m_sessionOwner(&NeteaseProvider::shared())
{
    m_sessionOwner->sessionExpired = [this](const SessionIdentity& identity) {
        handleSessionExpired(identity);
    };
    PlayerController::shared().setProvider(m_provider);
}

void AppState::notifyChanged()
{
    changed.publish();
}

void AppState::notifyDataContextChanged()
{
    notifyChanged();
    dataContextChanged.publish();
}

void AppState::setCurrentPage(Page page)
{
    if (m_currentPage == page) return;
    m_currentPage = page;
    notifyChanged();
}

void AppState::setIsNowPlayingExpanded(bool value)
{
    if (m_isNowPlayingExpanded == value) return;
    m_isNowPlayingExpanded = value;
    notifyChanged();
}

void AppState::setShowQueue(bool value)
{
    if (m_showQueue == value) return;
    m_showQueue = value;
    notifyChanged();
}

void AppState::setSelectedPlaylistID(const std::optional<QString>& value)
{
    if (m_selectedPlaylistID == value) return;
    m_selectedPlaylistID = value;
    notifyChanged();
}

void AppState::setSelectedRadioID(const std::optional<QString>& value)
{
    if (m_selectedRadioID == value) return;
    m_selectedRadioID = value;
    notifyChanged();
}

void AppState::setSelectedAlbumID(const std::optional<QString>& value)
{
    if (m_selectedAlbumID == value) return;
    m_selectedAlbumID = value;
    notifyChanged();
}

void AppState::setSelectedArtistID(const std::optional<QString>& value)
{
    if (m_selectedArtistID == value) return;
    m_selectedArtistID = value;
    notifyChanged();
}

void AppState::setCommentSong(const std::optional<Song>& song)
{
    m_commentSong = song;
    notifyChanged();
}

void AppState::setSearchQuery(const QString& query)
{
    if (m_searchQuery == query) return;
    m_searchQuery = query;
    notifyChanged();
}

void AppState::setNeedsReLogin(bool value)
{
    if (m_needsReLogin == value) return;
    m_needsReLogin = value;
    notifyChanged();
}

void AppState::setIsLoginPresented(bool value)
{
    if (m_isLoginPresented == value) return;
    m_isLoginPresented = value;
    notifyChanged();
}

AppState::NavigationEntry AppState::currentEntry() const
{
    switch (m_currentPage) {
    case Page::PlaylistDetail:
        return {m_currentPage, m_selectedPlaylistID.value_or(QString()), std::nullopt};
    case Page::RadioDetail:
        return {m_currentPage, m_selectedRadioID.value_or(QString()), std::nullopt};
    case Page::AlbumDetail:
        return {m_currentPage, m_selectedAlbumID.value_or(QString()), std::nullopt};
    case Page::ArtistDetail:
        return {m_currentPage, m_selectedArtistID.value_or(QString()), std::nullopt};
    case Page::SongComments:
        return {m_currentPage, m_commentSong ? m_commentSong->id : QString(), m_commentSong};
    default:
        return {m_currentPage, QString(), std::nullopt};
    }
}

void AppState::show(const NavigationEntry& entry)
{
    switch (entry.page) {
    case Page::PlaylistDetail:
        setSelectedPlaylistID(entry.id);
        break;
    case Page::RadioDetail:
        setSelectedRadioID(entry.id);
        break;
    case Page::AlbumDetail:
        setSelectedAlbumID(entry.id);
        break;
    case Page::ArtistDetail:
        setSelectedArtistID(entry.id);
        break;
    case Page::SongComments:
        if (entry.commentSong) setCommentSong(entry.commentSong);
        break;
    default:
        break;
    }
    setCurrentPage(entry.page);
}

QList<Page> AppState::pageHistory() const
{
    QList<Page> pages;
    pages.reserve(m_navigationHistory.size());
    for (const NavigationEntry& entry : m_navigationHistory) pages.append(entry.page);
    return pages;
}

void AppState::goBack()
{
    if (m_navigationHistory.isEmpty()) return;
    const NavigationEntry previous = m_navigationHistory.takeLast();
    show(previous);
    notifyChanged();
}

void AppState::switchToTopLevel(Page page)
{
    m_navigationHistory.clear();
    notifyChanged();
    setCurrentPage(page);
}

void AppState::navigate(const NavigationEntry& entry)
{
    const NavigationEntry current = currentEntry();
    if (entry == current) return;
    m_navigationHistory.append(current);
    show(entry);
    notifyChanged();
}

void AppState::openPlaylist(const QString& id)
{
    navigate({Page::PlaylistDetail, id, std::nullopt});
}

void AppState::openRadio(const QString& id)
{
    navigate({Page::RadioDetail, id, std::nullopt});
}

void AppState::openAlbum(const QString& id)
{
    navigate({Page::AlbumDetail, id, std::nullopt});
}

void AppState::openArtist(const QString& id)
{
    navigate({Page::ArtistDetail, id, std::nullopt});
}

void AppState::openComments(const Song& song)
{
    navigate({Page::SongComments, song.id, song});
}

QString AppState::dataContextKey() const
{
    return QStringLiteral("%1-%2-%3")
        .arg(m_isLoggedIn ? QStringLiteral("true") : QStringLiteral("false"),
            m_account ? m_account->userID : QStringLiteral("guest"))
        .arg(m_accountGeneration);
}

void AppState::handleSessionExpired(const SessionIdentity& identity)
{
    if (!m_isLoggedIn && !m_account) return;
    // 通知可能跨越挂起点才投递。除了 Provider 代次，还要同时核对当前账号
    // 与 cookie 指纹，避免 A 的迟到通知把已登录的 B 退出。
    if (!m_account || identity.accountID.isEmpty() || identity.accountID != m_account->userID) return;
    if (!m_sessionOwner->isCurrentSessionIdentity(identity)) return;
    CTLog::security().warn(QStringLiteral("登录状态已失效，请重新登录"));
    clearSession(false);
    setNeedsReLogin(true);
    setIsLoginPresented(true);
}

Task<void> AppState::restoreLoginState()
{
    if (m_isLoggedIn) co_return;
    if (!m_account) m_account = PersistenceStore::shared().loadCachedAccount();
    PlayerController::shared().setAccountIsVIP(m_account && m_account->isVIP);

    if (m_likedSongs.isEmpty() && ownsLibraryCache()) {
        const QList<Song> cachedSongs = PersistenceStore::shared().loadCachedLikedSongs();
        const QStringList cachedIDs = PersistenceStore::shared().loadCachedLikedSongIDs();
        applyLikedSongs(cachedSongs, cachedIDs.isEmpty() ? std::nullopt : std::make_optional(cachedIDs));
    }

    const auto cookie = NeteaseProvider::loadLoginCookie();
    if (!cookie || cookie->isEmpty()) {
        clearSession(false);
        co_return;
    }

    if (m_account) {
        m_isLoggedIn = true;
        notifyChanged();
    }

    const int generation = m_accountGeneration;
    try {
        const auto info = co_await m_provider->fetchAccountInfo(CancellationToken::none());
        if (generation != m_accountGeneration) co_return;
        if (info) {
            applyAccount(*info);
        } else {
            clearSession(true);
            co_return;
        }
    } catch (const MusicException& error) {
        CTLog::security().warn(
            QStringLiteral("恢复登录态失败: %1").arg(CTLog::sanitize(error.message())));
        if (generation != m_accountGeneration) co_return;
        if (!m_account) {
            m_isLoggedIn = false;
            notifyChanged();
        }
    }

    if (m_isLoggedIn) {
        co_await loadLikedSongs(true);
        co_await loadUserPlaylists();
    }
}

Task<void> AppState::didLogin(AccountInfo info)
{
    applyAccount(info);
    m_sessionOwner->clearCache();
    m_sessionOwner->resetSessionGuard();
    co_await loadLikedSongs(true);
    co_await loadUserPlaylists();
}

Task<void> AppState::performLogout()
{
    try {
        co_await m_provider->logout(CancellationToken::none());
    } catch (const MusicException&) {
    }
    m_sessionOwner->clearCache();
    clearSession(true);
}

void AppState::applyAccount(const AccountInfo& info)
{
    if (!m_account || m_account->userID != info.userID) resetAccountLibrary();
    m_account = info;
    m_isLoggedIn = true;
    m_needsReLogin = false;
    notifyDataContextChanged();
    PlayerController::shared().setAccountIsVIP(info.isVIP);
    if (!info.userID.isEmpty()) {
        CredentialStore::shared().save(info.userID, CredentialKey::NeteaseUserID);
    }
    PersistenceStore::shared().saveCachedAccount(info);
}

void AppState::clearSession(bool clearLikedCache)
{
    if (clearLikedCache && ownsLibraryCache()) {
        auto& store = PersistenceStore::shared();
        store.clearCachedLikedSongs();
        store.clearCachedUserPlaylists();
        store.removeSetting(QStringLiteral("cachedLibraryOwner"));
    }
    m_account.reset();
    m_isLoggedIn = false;
    PlayerController::shared().setAccountIsVIP(false);
    resetAccountLibrary();
    notifyDataContextChanged();
    PersistenceStore::shared().clearCachedAccount();
}

void AppState::resetAccountLibrary()
{
    ++m_accountGeneration;
    m_likeWriteCooldownUntil.reset();
    m_likesWriteError.clear();
    m_lastWriteError.clear();
    m_likeRequestsInFlight.clear();
    m_hasLoadedLikes = false;
    m_hasLoadedLikedSongs = false;
    m_likedReloadPending = false;
    m_likedIDs.clear();
    m_likedSongs.clear();
    ++m_likesVersion;
    m_userPlaylists.clear();
    m_isLoadingUserPlaylists = false;
    m_userPlaylistsLoadError.clear();
    m_isLoadingLikedSongs = false;
    m_likedSongsLoadError.clear();
}

bool AppState::ownsLibraryCache() const
{
    return m_account && !m_account->userID.isEmpty()
        && PersistenceStore::shared().loadSetting(QStringLiteral("cachedLibraryOwner")).toString() == m_account->userID;
}

bool AppState::claimLibraryCache()
{
    if (!m_account || m_account->userID.isEmpty()) return false;
    if (!ownsLibraryCache()) {
        auto& store = PersistenceStore::shared();
        store.clearCachedLikedSongs();
        store.clearCachedUserPlaylists();
        store.saveSetting(QStringLiteral("cachedLibraryOwner"), m_account->userID);
    }
    return true;
}

void AppState::persistUserPlaylists()
{
    ++m_playlistWriteRevision;
    if (claimLibraryCache()) PersistenceStore::shared().saveCachedUserPlaylists(m_userPlaylists);
}

bool AppState::canManagePlaylist(const Playlist& playlist) const
{
    if (!canPerformWrite() || playlist.source != SongSource::Netease) return false;
    if (playlist.specialType && *playlist.specialType == 5) return false;
    return m_account.has_value() && !m_account->userID.isEmpty()
        && playlist.creatorID.has_value() && *playlist.creatorID == m_account->userID;
}

QList<Playlist> AppState::writableUserPlaylists() const
{
    QList<Playlist> result;
    for (const Playlist& playlist : m_userPlaylists) {
        if (canManagePlaylist(playlist)) result.append(playlist);
    }
    return result;
}

Task<std::optional<Playlist>> AppState::createPlaylist(QString name, bool isPrivate)
{
    if (!canPerformWrite()) co_return std::nullopt;
    const int generation = m_accountGeneration;
    try {
        Playlist created = co_await m_social->createPlaylist(name, isPrivate, CancellationToken::none());
        if (generation != m_accountGeneration) co_return std::nullopt;
        // 创建动作本身证明归属；上游偶尔不回 creator.userId。
        if (!created.creatorID && m_account) created.creatorID = m_account->userID;
        m_userPlaylists.prepend(created);
        notifyChanged();
        persistUserPlaylists();
        co_return created;
    } catch (const MusicException& error) {
        if (generation != m_accountGeneration) co_return std::nullopt;
        CTLog::general().error(QStringLiteral("创建歌单失败: %1").arg(CTLog::sanitize(error.message())));
        m_lastWriteError = error.userFacingMessage();
        notifyChanged();
        co_return std::nullopt;
    }
}

Task<bool> AppState::deletePlaylist(Playlist playlist)
{
    if (!canManagePlaylist(playlist)) co_return false;
    const int generation = m_accountGeneration;
    try {
        co_await m_social->deletePlaylist(playlist.id, CancellationToken::none());
        if (generation != m_accountGeneration) co_return false;
        for (int i = m_userPlaylists.size() - 1; i >= 0; --i) {
            if (m_userPlaylists[i].id == playlist.id) m_userPlaylists.removeAt(i);
        }
        notifyChanged();
        persistUserPlaylists();
        m_navigationHistory.removeIf([&](const NavigationEntry& entry) {
            return entry.page == Page::PlaylistDetail && entry.id == playlist.id;
        });
        if (m_selectedPlaylistID && *m_selectedPlaylistID == playlist.id) {
            setCurrentPage(Page::MyMusic);
        }
        co_return true;
    } catch (const MusicException& error) {
        if (generation != m_accountGeneration) co_return false;
        CTLog::general().error(QStringLiteral("删除歌单失败: %1").arg(CTLog::sanitize(error.message())));
        m_lastWriteError = error.userFacingMessage();
        notifyChanged();
        co_return false;
    }
}

Task<bool> AppState::renamePlaylist(Playlist playlist, QString name)
{
    if (!canManagePlaylist(playlist)) co_return false;
    const int generation = m_accountGeneration;
    try {
        co_await m_social->updatePlaylistName(playlist.id, name, CancellationToken::none());
        if (generation != m_accountGeneration) co_return false;
        for (Playlist& item : m_userPlaylists) {
            if (item.id == playlist.id) {
                item.name = name;
                notifyChanged();
                break;
            }
        }
        persistUserPlaylists();
        co_return true;
    } catch (const MusicException& error) {
        if (generation != m_accountGeneration) co_return false;
        CTLog::general().error(QStringLiteral("重命名歌单失败: %1").arg(CTLog::sanitize(error.message())));
        m_lastWriteError = error.userFacingMessage();
        notifyChanged();
        co_return false;
    }
}

Task<bool> AppState::modifyPlaylist(Playlist playlist, QStringList songIDs, bool add)
{
    if (!canManagePlaylist(playlist) || songIDs.isEmpty()) co_return false;
    const int generation = m_accountGeneration;
    try {
        if (add) {
            co_await m_social->addSongsToPlaylist(playlist.id, songIDs, CancellationToken::none());
        } else {
            co_await m_social->removeSongsFromPlaylist(playlist.id, songIDs, CancellationToken::none());
        }
        if (generation != m_accountGeneration) co_return false;
        m_sessionOwner->clearCache();
        for (Playlist& item : m_userPlaylists) {
            if (item.id == playlist.id) {
                item.trackCount = qMax(0, item.trackCount + (add ? songIDs.size() : -songIDs.size()));
                notifyChanged();
                break;
            }
        }
        // 即使目标不在当前列表，也推进写版本，防止此前在途的整表读取覆盖它。
        persistUserPlaylists();
        co_return true;
    } catch (const MusicException& error) {
        if (generation != m_accountGeneration) co_return false;
        CTLog::general().error(QStringLiteral("%1歌曲失败: %2")
                                   .arg(add ? QStringLiteral("添加") : QStringLiteral("移除"),
                                       CTLog::sanitize(error.message())));
        m_lastWriteError = error.userFacingMessage();
        notifyChanged();
        co_return false;
    }
}

Task<bool> AppState::setPlaylistSubscription(Playlist playlist, bool subscribe)
{
    if (!canPerformWrite() || playlist.source != SongSource::Netease) co_return false;
    if (playlist.specialType && *playlist.specialType == 5) co_return false;
    if (canManagePlaylist(playlist)) co_return false;
    const int generation = m_accountGeneration;
    try {
        co_await m_social->subscribePlaylist(playlist.id, subscribe, CancellationToken::none());
        if (generation != m_accountGeneration) co_return true;
        if (subscribe) {
            bool updated = false;
            for (Playlist& item : m_userPlaylists) {
                if (item.id == playlist.id) {
                    item.isSubscribed = true;
                    updated = true;
                    break;
                }
            }
            if (!updated) {
                playlist.isSubscribed = true;
                m_userPlaylists.append(playlist);
            }
        } else {
            for (int i = m_userPlaylists.size() - 1; i >= 0; --i) {
                if (m_userPlaylists[i].id == playlist.id) m_userPlaylists.removeAt(i);
            }
        }
        persistUserPlaylists();
        notifyChanged();
        co_return true;
    } catch (const MusicException& error) {
        if (generation != m_accountGeneration) co_return false;
        m_lastWriteError = error.userFacingMessage();
        notifyChanged();
        co_return false;
    }
}

void AppState::clearWriteError()
{
    m_lastWriteError.clear();
    notifyChanged();
}

void AppState::publishWriteError(const MusicException& error)
{
    CTLog::general().error(QStringLiteral("写操作失败: %1").arg(CTLog::sanitize(error.message())));
    m_lastWriteError = error.userFacingMessage();
    notifyChanged();
}

bool AppState::isLiked(const QString& songID) const { return m_likedIDs.contains(songID); }

Task<void> AppState::loadLikedSongs(bool force)
{
    if (!m_isLoggedIn || m_isLoadingLikedSongs) co_return;
    if (m_hasLoadedLikes && m_hasLoadedLikedSongs && !force) co_return;
    if (!m_likeRequestsInFlight.isEmpty()) {
        m_likedReloadPending = true;
        co_return;
    }
    m_likedReloadPending = false;
    co_await performLikedSongsLoad();
    co_await reloadLikedSongsIfNeeded();
}

/// 加载期间用户点过心形时，那次响应已被丢弃；写请求都结束后重新拉一次。
Task<void> AppState::reloadLikedSongsIfNeeded()
{
    if (!m_likedReloadPending || !m_likeRequestsInFlight.isEmpty() || m_isLoadingLikedSongs) co_return;
    co_await loadLikedSongs(true);
}

void AppState::persistLikedCache()
{
    // 完整数据还没到手时内存里只有残缺的一部分，写下去会盖掉磁盘上的好数据
    if ((!m_hasLoadedLikes && !m_hasLoadedLikedSongs) || !claimLibraryCache()) return;
    if (m_hasLoadedLikes) PersistenceStore::shared().saveCachedLikedSongIDs(m_likedIDs.values());
    if (m_hasLoadedLikedSongs) PersistenceStore::shared().saveCachedLikedSongs(m_likedSongs);
}

Task<void> AppState::performLikedSongsLoad()
{
    const int generation = m_accountGeneration;
    const int writeRevision = m_likedWriteRevision;
    m_isLoadingLikedSongs = true;
    m_likedSongsLoadError.clear();
    auto finish = qScopeGuard([this, generation, writeRevision] {
        if (generation != m_accountGeneration) return;
        m_isLoadingLikedSongs = false;
        if (writeRevision != m_likedWriteRevision) m_likedReloadPending = true;
        notifyChanged();
    });
    notifyChanged();
    try {
        const QStringList ids = co_await m_provider->fetchLikedSongIDs(CancellationToken::none());
        if (generation != m_accountGeneration || writeRevision != m_likedWriteRevision) co_return;
        if (m_likedSongs.isEmpty() && ownsLibraryCache())
            applyLikedSongs(PersistenceStore::shared().loadCachedLikedSongs(), ids);
        else
            applyLikedSongs(m_likedSongs, ids);
        if (claimLibraryCache()) PersistenceStore::shared().saveCachedLikedSongIDs(ids);
        m_hasLoadedLikes = true;

        const QList<Song> songs = co_await m_provider->fetchLikedSongs(CancellationToken::none());
        if (generation != m_accountGeneration || writeRevision != m_likedWriteRevision) co_return;
        applyLikedSongs(songs, ids);
        if (claimLibraryCache()) PersistenceStore::shared().saveCachedLikedSongs(songs);
        m_hasLoadedLikedSongs = true;
    } catch (const MusicException& error) {
        if (generation != m_accountGeneration || writeRevision != m_likedWriteRevision) co_return;
        m_likedSongsLoadError = error.userFacingMessage();
        CTLog::general().error(QStringLiteral("加载喜欢的歌曲失败: %1").arg(CTLog::sanitize(error.message())));
    }
}

Task<void> AppState::loadUserPlaylists()
{
    if (!m_isLoggedIn || m_isLoadingUserPlaylists) co_return;
    const int generation = m_accountGeneration;
    const int writeRevision = m_playlistWriteRevision;
    if (m_userPlaylists.isEmpty() && ownsLibraryCache())
        m_userPlaylists = PersistenceStore::shared().loadCachedUserPlaylists();
    m_isLoadingUserPlaylists = true;
    m_userPlaylistsLoadError.clear();
    auto finish = qScopeGuard([this, generation] {
        if (generation != m_accountGeneration) return;
        m_isLoadingUserPlaylists = false;
        notifyChanged();
    });
    notifyChanged();
    try {
        const QList<Playlist> loaded = co_await m_provider->fetchUserPlaylists(CancellationToken::none());
        if (generation != m_accountGeneration || writeRevision != m_playlistWriteRevision) co_return;
        m_userPlaylists = loaded;
        if (claimLibraryCache()) PersistenceStore::shared().saveCachedUserPlaylists(loaded);
    } catch (const MusicException& error) {
        if (generation != m_accountGeneration || writeRevision != m_playlistWriteRevision) co_return;
        m_userPlaylistsLoadError = error.userFacingMessage();
        CTLog::general().error(QStringLiteral("加载歌单失败: %1").arg(CTLog::sanitize(error.message())));
    }
}

Task<bool> AppState::toggleLike(Song song)
{
    if (song.source != SongSource::Netease || !canPerformWrite()) co_return false;
    if (isLikeWriteCoolingDown()) co_return m_likedIDs.contains(song.id);
    if (m_likeRequestsInFlight.contains(song.id)) co_return m_likedIDs.contains(song.id);
    m_likeRequestsInFlight.insert(song.id);
    const int generation = m_accountGeneration;
    ++m_likedWriteRevision;

    const bool wasLiked = m_likedIDs.contains(song.id);
    updateLikedID(song.id, !wasLiked);
    QList<Song> optimistic;
    for (const Song& item : std::as_const(m_likedSongs)) {
        if (item.id != song.id) optimistic.append(item);
    }
    if (!wasLiked) optimistic.prepend(song);
    m_likedSongs = optimistic;
    notifyChanged();

    try {
        co_await m_provider->likeSong(song.id, !wasLiked, CancellationToken::none());
        if (generation != m_accountGeneration) co_return false;
        persistLikedCache();
        m_likesWriteError.clear();
        m_likeRequestsInFlight.remove(song.id);
        ++m_likedWriteRevision;
        notifyChanged();
        if (m_likedReloadPending) detach(reloadLikedSongsIfNeeded());
        co_return !wasLiked;
    } catch (const MusicException& error) {
        if (generation != m_accountGeneration) co_return false;
        CTLog::general().error(QStringLiteral("收藏操作失败: %1").arg(CTLog::sanitize(error.message())));
        updateLikedID(song.id, wasLiked);
        QList<Song> reverted;
        for (const Song& item : std::as_const(m_likedSongs)) {
            if (item.id != song.id) reverted.append(item);
        }
        if (wasLiked) reverted.prepend(song);
        m_likedSongs = reverted;
        notifyChanged();
        persistLikedCache();
        m_lastWriteError = error.userFacingMessage();
        notifyChanged();
        if (isWriteThrottled(error)) {
            enterLikeWriteCooldown();
        }
        m_likeRequestsInFlight.remove(song.id);
        ++m_likedWriteRevision;
        if (m_likedReloadPending) detach(reloadLikedSongsIfNeeded());
        co_return wasLiked;
    }
}

int AppState::likeCooldownRemaining() const
{
    if (!m_likeWriteCooldownUntil) return 0;
    const double remaining =
        QDateTime::currentDateTime().msecsTo(*m_likeWriteCooldownUntil) / 1000.0;
    return remaining > 0 ? static_cast<int>(std::ceil(remaining)) : 0;
}

void AppState::enterLikeWriteCooldown()
{
    m_likeWriteCooldownUntil =
        QDateTime::currentDateTime().addSecs(ClearToneConstants::likeWriteCooldownSeconds);
    m_likesWriteError = QStringLiteral("操作太频繁，请稍后再试");
    notifyChanged();
}

bool AppState::isWriteThrottled(const MusicException& error)
{
    switch (error.kind()) {
    case MusicErrorKind::ApiError:
        return error.code() == 405 || error.code() == 524;
    case MusicErrorKind::RateLimited:
        return true;
    default:
        return false;
    }
}

void AppState::applyLikedSongs(const QList<Song>& songs, const std::optional<QStringList>& ids)
{
    m_likedSongs = songs;
    if (ids) {
        m_likedIDs = QSet<QString>(ids->begin(), ids->end());
    } else {
        m_likedIDs.clear();
        for (const Song& song : songs) m_likedIDs.insert(song.id);
    }
    m_likesVersion += 1;
    notifyChanged();
}

void AppState::updateLikedID(const QString& songID, bool isLiked)
{
    if (isLiked) {
        m_likedIDs.insert(songID);
    } else {
        m_likedIDs.remove(songID);
    }
    m_likesVersion += 1;
    notifyChanged();
}

} // namespace ct

#pragma once

#include "Core/Async.h"
#include "Core/Event.h"
#include "Core/Models/MusicModels.h"
#include "Core/Models/MusicProvider.h"
#include "Core/Models/MusicSocialProvider.h"

#include <QDateTime>
#include <QList>
#include <QSet>
#include <QString>
#include <QUuid>

#include <functional>
#include <optional>

namespace ct {

class NeteaseProvider;
struct SessionIdentity;

enum class Page {
    Discover,
    Search,
    TopList,
    Radio,
    PersonalFM,
    MyMusic,
    Liked,
    Local,
    Recent,
    Messages,
    Profile,
    PlaylistDetail,
    RadioDetail,
    AlbumDetail,
    ArtistDetail,
    SongComments,
    Settings,
};

namespace page {
QString displayName(Page page);
QString glyph(Page page);
bool isDetail(Page page);
QList<Page> sidebarPages();
} // namespace page

class AppState {
public:
    static AppState& shared();

    explicit AppState(IMusicProvider* provider = nullptr, IMusicSocialProvider* social = nullptr);

    IMusicProvider* provider() const { return m_provider; }
    IMusicSocialProvider* social() const { return m_social; }
    NeteaseProvider* sessionOwner() const { return m_sessionOwner; }

    Event<> changed;
    Event<> dataContextChanged;

    Page currentPage() const { return m_currentPage; }
    void setCurrentPage(Page page);

    bool isNowPlayingExpanded() const { return m_isNowPlayingExpanded; }
    void setIsNowPlayingExpanded(bool value);

    bool showQueue() const { return m_showQueue; }
    void setShowQueue(bool value);

    std::optional<AccountInfo> account() const { return m_account; }
    bool isLoggedIn() const { return m_isLoggedIn; }

    std::optional<QString> selectedPlaylistID() const { return m_selectedPlaylistID; }
    void setSelectedPlaylistID(const std::optional<QString>& value);
    std::optional<QString> selectedRadioID() const { return m_selectedRadioID; }
    void setSelectedRadioID(const std::optional<QString>& value);
    std::optional<QString> selectedAlbumID() const { return m_selectedAlbumID; }
    void setSelectedAlbumID(const std::optional<QString>& value);
    std::optional<QString> selectedArtistID() const { return m_selectedArtistID; }
    void setSelectedArtistID(const std::optional<QString>& value);

    std::optional<Song> commentSong() const { return m_commentSong; }
    void setCommentSong(const std::optional<Song>& song);

    QString searchQuery() const { return m_searchQuery; }
    void setSearchQuery(const QString& query);

    QList<Page> pageHistory() const;
    bool canGoBack() const { return !m_navigationHistory.isEmpty(); }
    void goBack();
    void switchToTopLevel(Page page);

    void openPlaylist(const QString& id);
    void openRadio(const QString& id);
    void openAlbum(const QString& id);
    void openArtist(const QString& id);
    void openComments(const Song& song);

    const QList<Song>& likedSongs() const { return m_likedSongs; }
    int likesVersion() const { return m_likesVersion; }
    const QList<Playlist>& userPlaylists() const { return m_userPlaylists; }
    bool isLoadingUserPlaylists() const { return m_isLoadingUserPlaylists; }
    const QString& userPlaylistsLoadError() const { return m_userPlaylistsLoadError; }
    bool isLoadingLikedSongs() const { return m_isLoadingLikedSongs; }
    const QString& likedSongsLoadError() const { return m_likedSongsLoadError; }

    bool needsReLogin() const { return m_needsReLogin; }
    void setNeedsReLogin(bool value);
    bool isLoginPresented() const { return m_isLoginPresented; }
    void setIsLoginPresented(bool value);

    QString dataContextKey() const;
    bool canPerformWrite() const { return m_isLoggedIn && !m_needsReLogin; }
    bool canManagePlaylist(const Playlist& playlist) const;
    QList<Playlist> writableUserPlaylists() const;
    int currentAccountGeneration() const { return m_accountGeneration; }

    Task<void> restoreLoginState();
    Task<void> didLogin(AccountInfo info);
    Task<void> performLogout();
    void applyAccount(const AccountInfo& info);

    // 写操作协程按值持有跨挂起点参数，调用方菜单或窗口可能先销毁。
    Task<std::optional<Playlist>> createPlaylist(QString name, bool isPrivate);
    Task<bool> deletePlaylist(Playlist playlist);
    Task<bool> renamePlaylist(Playlist playlist, QString name);
    Task<bool> modifyPlaylist(Playlist playlist, QStringList songIDs, bool add);
    Task<bool> setPlaylistSubscription(Playlist playlist, bool subscribe);

    QString lastWriteError() const { return m_lastWriteError; }
    void clearWriteError();
    void publishWriteError(const MusicException& error);

    bool isLiked(const QString& songID) const;
    Task<void> loadLikedSongs(bool force = false);
    Task<void> loadUserPlaylists();
    Task<bool> toggleLike(Song song);

    QString likesWriteError() const { return m_likesWriteError; }
    int likeCooldownRemaining() const;
    bool isLikeWriteCoolingDown() const { return likeCooldownRemaining() > 0; }

    static bool isWriteThrottled(const MusicException& error);

private:
    /// 返回栈里的一格：页面 + 当时打开的是哪一个。各详情页的 id 是共用的一份，
    /// 只存 Page 的话「专辑 A → 歌手 → 专辑 B」返回时看到的仍是专辑 B。
    struct NavigationEntry {
        Page page = Page::Discover;
        QString id;
        std::optional<Song> commentSong;

        bool operator==(const NavigationEntry& other) const { return page == other.page && id == other.id; }
    };
    NavigationEntry currentEntry() const;
    void show(const NavigationEntry& entry);
    void navigate(const NavigationEntry& entry);

    Task<void> performLikedSongsLoad();
    Task<void> reloadLikedSongsIfNeeded();
    void persistLikedCache();

    void handleSessionExpired(const SessionIdentity& identity);
    void clearSession(bool clearLikedCache);
    void resetAccountLibrary();
    bool ownsLibraryCache() const;
    bool claimLibraryCache();
    void persistUserPlaylists();
    void applyLikedSongs(const QList<Song>& songs, const std::optional<QStringList>& ids);
    void updateLikedID(const QString& songID, bool isLiked);
    void notifyChanged();
    void notifyDataContextChanged();
    void enterLikeWriteCooldown();

    IMusicProvider* m_provider;
    IMusicSocialProvider* m_social;
    NeteaseProvider* m_sessionOwner;

    Page m_currentPage = Page::Discover;
    bool m_isNowPlayingExpanded = false;
    bool m_showQueue = false;
    std::optional<AccountInfo> m_account;
    bool m_isLoggedIn = false;
    std::optional<QString> m_selectedPlaylistID;
    std::optional<QString> m_selectedRadioID;
    std::optional<QString> m_selectedAlbumID;
    std::optional<QString> m_selectedArtistID;
    std::optional<Song> m_commentSong;
    QString m_searchQuery;
    QList<NavigationEntry> m_navigationHistory;

    QList<Song> m_likedSongs;
    int m_likesVersion = 0;
    QList<Playlist> m_userPlaylists;
    bool m_isLoadingUserPlaylists = false;
    QString m_userPlaylistsLoadError;
    bool m_isLoadingLikedSongs = false;
    QString m_likedSongsLoadError;
    int m_likedWriteRevision = 0;
    int m_playlistWriteRevision = 0;
    bool m_needsReLogin = false;
    bool m_isLoginPresented = false;
    QSet<QString> m_likedIDs;
    bool m_hasLoadedLikes = false;
    bool m_hasLoadedLikedSongs = false;
    /// 收藏加载被心形点击打断，写完后要补拉一次
    bool m_likedReloadPending = false;
    QSet<QString> m_likeRequestsInFlight;
    std::optional<QDateTime> m_likeWriteCooldownUntil;
    QString m_likesWriteError;
    QString m_lastWriteError;
    int m_accountGeneration = 0;
};

} // namespace ct

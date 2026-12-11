#include <QtTest>

#include "App/AppState.h"
#include "Core/Persistence/PersistenceStore.h"
#include "Core/Security/CredentialStore.h"
#include "TestSupport.h"

#include <QMenu>

#include <stdexcept>

using namespace ct;
using namespace ct::tests;

namespace {

AccountInfo account(const QString& id)
{
    AccountInfo value;
    value.userID = id;
    value.nickname = id;
    return value;
}

Song song(const QString& id)
{
    Song value;
    value.id = id;
    value.title = QStringLiteral("歌曲-") + id;
    value.source = SongSource::Netease;
    return value;
}

Playlist playlist(const QString& id, int trackCount)
{
    Playlist value;
    value.id = id;
    value.name = QStringLiteral("歌单-") + id;
    value.trackCount = trackCount;
    value.creatorID = QStringLiteral("account-a");
    value.source = SongSource::Netease;
    return value;
}

Playlist playlistBy(const QString& id, const std::optional<QString>& creator, bool subscribed = false)
{
    Playlist value = playlist(id, 2);
    value.creatorID = creator;
    value.isSubscribed = subscribed;
    return value;
}

class DelayedLikeProvider : public StubMusicProvider {
public:
    TestGate firstGate;
    TestGate secondGate;
    bool failFirst = false;
    int calls = 0;
    QStringList requestedIDs;

    Task<void> likeSong(const QString& id, bool, CancellationToken) override
    {
        const int index = calls++;
        requestedIDs.append(id);
        if (index == 0) co_await firstGate;
        else co_await secondGate;
        if (index == 0 && failFirst) {
            throw MusicException::unknown(QStringLiteral("A 账户迟到失败"));
        }
    }
};

class DelayedPlaylistProvider : public StubMusicProvider {
public:
    QList<Playlist> playlists;

    Task<QList<Playlist>> fetchUserPlaylists(CancellationToken) override
    {
        co_return playlists;
    }
};

class DelayedPlaylistSocial : public StubSocialProvider {
public:
    TestGate addGate;
    int addCalls = 0;
    int completedAdds = 0;
    QString playlistID;
    QStringList songIDs;

    Task<void> addSongsToPlaylist(
        const QString& id, const QStringList& songs, CancellationToken) override
    {
        ++addCalls;
        playlistID = id;
        songIDs = songs;
        co_await addGate;
        ++completedAdds;
    }
};

class OwnershipSocial : public StubSocialProvider {
public:
    int deletes = 0;
    int renames = 0;
    int adds = 0;
    int removes = 0;
    int subscribes = 0;
    Task<void> deletePlaylist(const QString&, CancellationToken) override
    {
        ++deletes;
        co_return;
    }
    Task<void> updatePlaylistName(const QString&, const QString&, CancellationToken) override
    {
        ++renames;
        co_return;
    }
    Task<void> addSongsToPlaylist(const QString&, const QStringList&, CancellationToken) override
    {
        ++adds;
        co_return;
    }
    Task<void> removeSongsFromPlaylist(const QString&, const QStringList&, CancellationToken) override
    {
        ++removes;
        co_return;
    }
    Task<void> subscribePlaylist(const QString&, bool, CancellationToken) override
    {
        ++subscribes;
        co_return;
    }
};

void resetUserState()
{
    CredentialStore::shared().remove(CredentialKey::NeteaseCookie);
    CredentialStore::shared().remove(CredentialKey::NeteaseUserID);
    PersistenceStore::shared().clearCachedAccount();
    PersistenceStore::shared().clearCachedLikedSongs();
    PersistenceStore::shared().clearCachedUserPlaylists();
    PersistenceStore::shared().removeSetting(QStringLiteral("cachedLibraryOwner"));
}

int trackCount(const AppState& app, const QString& id)
{
    for (const Playlist& item : app.userPlaylists()) {
        if (item.id == id) return item.trackCount;
    }
    return -1;
}

template <typename T> T syncValue(Task<T> task)
{
    bool done = false;
    task.onComplete([&done] { done = true; });
    task.start();
    if (!until([&done] { return done; })) throw std::runtime_error("task timeout");
    return task.takeResult();
}

void triggerAddFromMenu(AppState& app)
{
    QMenu menu;
    const Playlist captured = playlist(QStringLiteral("target"), 7);
    const Song selected = song(QStringLiteral("menu-song"));
    menu.addAction(captured.name, [&app, captured, selected] {
        detach(app.modifyPlaylist(captured, {selected.id}, true));
    });
    menu.actions().first()->trigger();
}

} // namespace

class AppStateWriteTests : public QObject {
    Q_OBJECT

private slots:
    void init() { resetUserState(); }
    void cleanup() { resetUserState(); }

    void staleLikeCompletionDoesNotTouchNextAccount_data()
    {
        QTest::addColumn<bool>("failFirst");
        QTest::newRow("success") << false;
        QTest::newRow("failure") << true;
    }

    void staleLikeCompletionDoesNotTouchNextAccount()
    {
        QFETCH(bool, failFirst);
        DelayedLikeProvider provider;
        provider.failFirst = failFirst;
        AppState app(&provider);
        app.applyAccount(account(QStringLiteral("account-a")));
        const Song selected = song(QStringLiteral("shared-song"));

        Task<bool> first = app.toggleLike(selected);
        bool firstDone = false;
        first.onComplete([&firstDone] { firstDone = true; });
        first.start();
        QCOMPARE(provider.calls, 1);
        QVERIFY(app.isLiked(selected.id));

        app.applyAccount(account(QStringLiteral("account-b")));
        QVERIFY(!app.isLiked(selected.id));

        Task<bool> second = app.toggleLike(selected);
        bool secondDone = false;
        second.onComplete([&secondDone] { secondDone = true; });
        second.start();
        QCOMPARE(provider.calls, 2);
        QCOMPARE(provider.requestedIDs,
            QStringList({QStringLiteral("shared-song"), QStringLiteral("shared-song")}));
        QVERIFY(app.isLiked(selected.id));

        provider.firstGate.open();
        QTRY_VERIFY(firstDone);
        QVERIFY(!first.takeResult());

        QCOMPARE(app.account()->userID, QStringLiteral("account-b"));
        QVERIFY(app.isLiked(selected.id));
        QCOMPARE(app.likedSongs().size(), 1);
        QCOMPARE(app.likedSongs().first().id, selected.id);
        QVERIFY(app.lastWriteError().isEmpty());

        Task<bool> duplicate = app.toggleLike(selected);
        duplicate.start();
        QVERIFY(duplicate.isDone());
        QVERIFY(duplicate.takeResult());
        QCOMPARE(provider.calls, 2);

        provider.secondGate.open();
        QTRY_VERIFY(secondDone);
        QVERIFY(second.takeResult());
        QVERIFY(app.isLiked(selected.id));
        QCOMPARE(app.likedSongs().size(), 1);
    }

    void ownershipAndSubscriptionRulesGateEveryWrite()
    {
        DelayedPlaylistProvider provider;
        provider.playlists = {
            playlistBy(QStringLiteral("owned"), QStringLiteral("account-a")),
            playlistBy(QStringLiteral("collected"), QStringLiteral("other"), true),
            playlistBy(QStringLiteral("public"), QStringLiteral("other")),
            playlistBy(QStringLiteral("unknown"), std::nullopt),
        };
        OwnershipSocial social;
        AppState app(&provider, &social);
        app.applyAccount(account(QStringLiteral("account-a")));
        syncWait(app.loadUserPlaylists());

        const Playlist owned = provider.playlists[0];
        const Playlist collected = provider.playlists[1];
        const Playlist publicList = provider.playlists[2];
        const Playlist unknown = provider.playlists[3];
        QVERIFY(app.canManagePlaylist(owned));
        QVERIFY(!app.canManagePlaylist(collected));
        QVERIFY(!app.canManagePlaylist(publicList));
        QVERIFY(!app.canManagePlaylist(unknown));
        QCOMPARE(app.writableUserPlaylists().size(), 1);

        QCOMPARE(syncValue(app.deletePlaylist(collected)), false);
        QCOMPARE(syncValue(app.renamePlaylist(publicList, QStringLiteral("x"))), false);
        QCOMPARE(syncValue(app.modifyPlaylist(publicList, {QStringLiteral("s")}, true)), false);
        QCOMPARE(syncValue(app.deletePlaylist(unknown)), false);
        QCOMPARE(social.deletes, 0);
        QCOMPARE(social.renames, 0);
        QCOMPARE(social.adds, 0);
        QCOMPARE(social.removes, 0);

        QCOMPARE(syncValue(app.deletePlaylist(owned)), true);
        QCOMPARE(social.deletes, 1);
        QCOMPARE(syncValue(app.setPlaylistSubscription(collected, false)), true);
        QCOMPARE(syncValue(app.setPlaylistSubscription(publicList, true)), true);
        QCOMPARE(social.subscribes, 2);
        QVERIFY(!app.userPlaylists().contains(collected));
        bool publicSubscribed = false;
        for (const Playlist& item : app.userPlaylists()) {
            if (item.id == publicList.id) publicSubscribed = item.isSubscribed;
        }
        QVERIFY(publicSubscribed);
    }

    void modifyPlaylistSurvivesMenuDestruction()
    {
        DelayedPlaylistProvider provider;
        provider.playlists = {playlist(QStringLiteral("target"), 7),
            playlist(QStringLiteral("other"), 3)};
        DelayedPlaylistSocial social;
        AppState app(&provider, &social);
        app.applyAccount(account(QStringLiteral("account-a")));
        syncWait(app.loadUserPlaylists());

        triggerAddFromMenu(app);

        QCOMPARE(social.addCalls, 1);
        QCOMPARE(social.playlistID, QStringLiteral("target"));
        QCOMPARE(social.songIDs, QStringList{QStringLiteral("menu-song")});
        QCOMPARE(trackCount(app, QStringLiteral("target")), 7);

        social.addGate.open();
        QTRY_COMPARE(social.completedAdds, 1);
        QTRY_COMPARE(trackCount(app, QStringLiteral("target")), 8);
        QCOMPARE(trackCount(app, QStringLiteral("other")), 3);
    }
};

QTEST_MAIN(AppStateWriteTests)
#include "tst_app_state_writes.moc"

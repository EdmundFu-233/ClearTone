#include <QtTest>

#include "App/AppState.h"
#include "Core/Discover/TopListSession.h"
#include "Core/Lyrics/LyricsSession.h"
#include "Core/Networking/HTTPClient.h"
#include "Core/Persistence/PersistenceStore.h"
#include "Core/Platform/SingleInstance.h"
#include "Core/Search/SearchAssistStore.h"
#include "Core/Security/CredentialStore.h"
#include "Playback/PlayQueue.h"
#include "Providers/Local/LocalProvider.h"
#include "TestSupport.h"

#include <QDir>
#include <QFile>
#include <QJsonDocument>
#include <QJsonObject>
#include <QScopeGuard>
#include <QTcpServer>
#include <QTcpSocket>
#include <QTemporaryDir>
#include <QThread>

using namespace ct;
using namespace ct::tests;

namespace {

Song song(const QString& id)
{
    Song value;
    value.id = id;
    value.title = id;
    value.source = SongSource::Netease;
    return value;
}

AccountInfo account(const QString& id)
{
    AccountInfo value;
    value.userID = id;
    value.nickname = id;
    return value;
}

QByteArray readFile(const QString& path)
{
    QFile file(path);
    return file.open(QIODevice::ReadOnly) ? file.readAll() : QByteArray();
}

void writeFile(const QString& path, const QByteArray& data)
{
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(data);
}

Task<QList<TopList>> gatedTopLists(TestGate* gate)
{
    co_await *gate;
    co_return QList<TopList>{TopList{}};
}

Task<LyricResult> gatedLyrics(TestGate* gate)
{
    co_await *gate;
    co_return LyricResult{};
}

/// 收藏接口的桩：记住写入，读取可以挂起一次
class LikesProvider : public StubMusicProvider {
public:
    TestGate firstRead;
    int reads = 0;
    QStringList liked{QStringLiteral("old")};

    Task<QStringList> fetchLikedSongIDs(CancellationToken) override
    {
        const QStringList snapshot = liked;
        if (reads++ == 0) co_await firstRead;
        co_return snapshot;
    }
    Task<QList<Song>> fetchLikedSongs(CancellationToken) override
    {
        QList<Song> songs;
        for (const QString& id : std::as_const(liked)) songs.append(song(id));
        co_return songs;
    }
    Task<void> likeSong(const QString& id, bool like, CancellationToken) override
    {
        liked.removeAll(id);
        if (like) liked.prepend(id);
        co_return;
    }
};

} // namespace

class ReviewRegressionTests : public QObject {
    Q_OBJECT

private slots:
    // 随机模式下「下一首播放」原先只改了位置，实际仍是抽签
    void shuffleHonoursPlayNext()
    {
        for (int round = 0; round < 20; ++round) {
            PlayQueue queue;
            QList<Song> songs;
            for (int i = 0; i < 30; ++i) songs.append(song(QString::number(i)));
            queue.replace(songs);
            queue.mode = PlayMode::Shuffle;
            queue.insertNext(song(QStringLiteral("later")));
            queue.insertNext(song(QStringLiteral("first")));
            QCOMPARE(queue.next()->song.id, QStringLiteral("first"));
            QCOMPARE(queue.next()->song.id, QStringLiteral("later"));
            QCOMPARE(queue.previous()->song.id, QStringLiteral("first"));
        }
    }

    void backRestoresThePreviousDetail()
    {
        StubMusicProvider provider;
        AppState app(&provider);
        app.openAlbum(QStringLiteral("A"));
        app.openArtist(QStringLiteral("R"));
        app.openAlbum(QStringLiteral("B"));
        app.openAlbum(QStringLiteral("B"));
        app.goBack();
        QCOMPARE(app.currentPage(), Page::ArtistDetail);
        app.goBack();
        QCOMPARE(app.currentPage(), Page::AlbumDetail);
        QCOMPARE(app.selectedAlbumID().value_or(QString()), QStringLiteral("A"));
        // 同类详情之间跳转（相似歌单、专辑到专辑）也要能退回来
        app.openAlbum(QStringLiteral("C"));
        app.goBack();
        QCOMPARE(app.selectedAlbumID().value_or(QString()), QStringLiteral("A"));
        app.goBack();
        QCOMPARE(app.currentPage(), Page::Discover);
        QVERIFY(!app.canGoBack());
    }

    // 加载收藏期间点一次心形：旧响应作废后必须补拉，且不得把残缺列表写进磁盘
    void likingDuringLoadTriggersReload()
    {
        auto& store = PersistenceStore::shared();
        LikesProvider provider;
        AppState app(&provider);
        app.applyAccount(account(QStringLiteral("likes-account")));
        store.saveSetting(QStringLiteral("cachedLibraryOwner"), QStringLiteral("likes-account"));
        store.saveCachedLikedSongs({song(QStringLiteral("old")), song(QStringLiteral("older"))});

        bool loaded = false;
        auto load = app.loadLikedSongs(true);
        load.onComplete([&loaded] { loaded = true; });
        load.start();
        QVERIFY(syncWait(app.toggleLike(song(QStringLiteral("new")))));
        QCOMPARE(store.loadCachedLikedSongs().size(), 2);

        provider.firstRead.open();
        QTRY_VERIFY(loaded);
        QCOMPARE(app.likedSongs().size(), 2);
        QVERIFY(app.isLiked(QStringLiteral("old")));
        QVERIFY(app.isLiked(QStringLiteral("new")));
    }

    // 窗口关掉后迟到的响应不得再碰已释放的对象（配合 ASan 运行最灵敏）
    void sessionsSurviveDestructionWhileLoading()
    {
        TestGate gate;
        StubSocialProvider social;
        social.topListsHandler = [&gate](CancellationToken) { return gatedTopLists(&gate); };
        int notifications = 0;
        auto topLists = std::make_unique<TopListSession>(&social);
        topLists->onChanged = [&notifications] { ++notifications; };
        detach(topLists->loadAsync());

        StubMusicProvider music;
        music.lyricsHandler = [&gate](QString, CancellationToken) { return gatedLyrics(&gate); };
        auto lyrics = std::make_unique<LyricsSession>([&music](const Song&) { return &music; });
        lyrics->onChanged = [&notifications] { ++notifications; };
        const Song current = song(QStringLiteral("1"));
        detach(lyrics->loadAsync(&current));

        InMemorySearchAssistPersistence persistence;
        auto assist = std::make_unique<SearchAssistStore>(&persistence, &social);
        assist->querySuggestions(QStringLiteral("abc"));

        topLists.reset();
        lyrics.reset();
        assist.reset();
        const int before = notifications;
        gate.open();
        QTest::qWait(350);
        QCOMPARE(notifications, before);
    }

    void unreadableSettingsAreNotOverwritten()
    {
#ifdef Q_OS_WIN
        QSKIP("依赖 POSIX 权限位");
#endif
        PersistenceStore store;
        const QString path = QDir(store.storageRoot()).filePath(QStringLiteral("settings.json"));
        const auto cleanup = qScopeGuard([&path] { QFile::remove(path); });
        QFile::remove(path);
        writeFile(path, R"({"keep":1})");
        QFile::setPermissions(path, {});
        if (QFile(path).open(QIODevice::ReadOnly)) QSKIP("当前用户不受权限位限制");

        store.saveSetting(QStringLiteral("added"), 2);
        QFile::setPermissions(path, QFile::ReadOwner | QFile::WriteOwner);
        QCOMPARE(readFile(path), QByteArray(R"({"keep":1})"));

        store.saveSetting(QStringLiteral("more"), 3);
        const QJsonObject saved = QJsonDocument::fromJson(readFile(path)).object();
        QCOMPARE(saved.value(QStringLiteral("keep")).toInt(), 1);
        QCOMPARE(saved.value(QStringLiteral("added")).toInt(), 2);
        QCOMPARE(saved.value(QStringLiteral("more")).toInt(), 3);
    }

    void undecodableCredentialsSurviveOtherWrites()
    {
        QTemporaryDir dir;
        const QString path = dir.filePath(QStringLiteral("credentials.json"));
        writeFile(path, R"({"values":{"netease_cookie":"future:abc"}})");
        CredentialStore store(path);
        QVERIFY(!store.has(CredentialKey::NeteaseCookie));
        store.save(QStringLiteral("42"), CredentialKey::NeteaseUserID);
        QVERIFY(readFile(path).contains("future:abc"));
        store.save(QStringLiteral("MUSIC_U=new"), CredentialKey::NeteaseCookie);
        QVERIFY(!readFile(path).contains("future:abc"));
        QCOMPARE(CredentialStore(path).load(CredentialKey::NeteaseCookie).value_or(QString()),
            QStringLiteral("MUSIC_U=new"));
    }

    // 硬盘没插时导入一首歌，不得把硬盘上的曲目从曲库里抹掉
    void importKeepsUnreachableLibraryEntries()
    {
        auto& store = PersistenceStore::shared();
        QTemporaryDir dir;
        const QString offline = dir.filePath(QStringLiteral("unmounted/a.mp3"));
        const QString deleted = dir.filePath(QStringLiteral("deleted.mp3"));
        store.saveLocalLibrary({offline, deleted});

        LocalProvider provider;
        syncWait(provider.importFiles({}));
        QCOMPARE(store.loadLocalLibrary(), QStringList({offline, deleted}));

        syncWait(provider.restoreLibrary());
        syncWait(provider.importFiles({}));
        QCOMPARE(store.loadLocalLibrary(), QStringList({offline}));
        store.saveLocalLibrary({});
    }

    // 2xx 但正文断在半路：必须算失败，否则半截内容会被缓存
    void truncatedResponseIsAnError()
    {
        QTcpServer server;
        QVERIFY(server.listen(QHostAddress::LocalHost));
        connect(&server, &QTcpServer::newConnection, &server, [&server] {
            QTcpSocket* socket = server.nextPendingConnection();
            connect(socket, &QTcpSocket::readyRead, socket, [socket] {
                socket->write("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\npartial");
                socket->disconnectFromHost();
            });
        });
        HTTPClient client(nullptr, false);
        bool failed = false;
        try {
            syncWait(fetch(&client, QUrl(QStringLiteral("http://127.0.0.1:%1/").arg(server.serverPort()))));
        } catch (const MusicException&) {
            failed = true;
        }
        QVERIFY(failed);
    }

    void secondInstanceActivatesTheFirst()
    {
        QTemporaryDir dir;
        SingleInstance first(dir.path());
        int activations = 0;
        first.onActivateRequested = [&activations] { ++activations; };
        QVERIFY(first.acquire());

        // 真实场景是另一个进程；应答要靠第一个实例的事件循环，所以放到线程里等
        bool acquired = true;
        std::unique_ptr<QThread> thread(QThread::create([&] {
            SingleInstance second(dir.path());
            acquired = second.acquire(0);
        }));
        thread->start();
        QTRY_VERIFY(thread->isFinished());
        QVERIFY(!acquired);
        QTRY_COMPARE(activations, 1);

        QTemporaryDir other;
        SingleInstance separate(other.path());
        QVERIFY(separate.acquire(0));
    }

private:
    static Task<int> fetch(HTTPClient* client, QUrl url)
    {
        const HTTPResponse response
            = co_await client->get(url, {}, 5000, CancellationToken::none());
        co_return response.statusCode;
    }
};

QTEST_MAIN(ReviewRegressionTests)
#include "tst_review_regressions.moc"

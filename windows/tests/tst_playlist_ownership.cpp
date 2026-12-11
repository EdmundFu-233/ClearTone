#include <QtTest>

#include "Core/Models/ModelJson.h"
#include "Providers/Netease/NeteaseProvider.h"

using namespace ct;

class PlaylistOwnershipTests : public QObject {
    Q_OBJECT

private slots:
    void mapsCreatorAndExplicitSubscriptionState()
    {
        const QJsonObject object = QJsonDocument::fromJson(R"({
            "id": 7,
            "name": "收藏来的",
            "trackCount": 3,
            "creator": {"userId": 42, "nickname": "别人"},
            "subscribed": true,
            "specialType": 5,
            "subCount": 999
        })").object();
        const Playlist playlist = NeteaseProvider::mapPlaylist(object);
        QCOMPARE(playlist.creatorID, std::optional<QString>(QStringLiteral("42")));
        QVERIFY(playlist.isSubscribed);
        QCOMPARE(playlist.specialType, std::optional<int>(5));
    }

    void legacyCacheWithoutOwnershipFieldsStaysUnknown()
    {
        const QJsonObject legacy = QJsonDocument::fromJson(R"({
            "id": "old", "name": "旧缓存", "trackCount": 2,
            "isSubscribed": false, "source": "netease"
        })").object();
        const std::optional<Playlist> playlist = playlistFromJson(legacy);
        QVERIFY(playlist.has_value());
        QVERIFY(!playlist->creatorID.has_value());
        QVERIFY(!playlist->specialType.has_value());
        QVERIFY(!playlist->isSubscribed);

        const QJsonObject roundTrip = toJson(*playlist);
        QVERIFY(!roundTrip.contains(QStringLiteral("creatorID")));
    }
};

QTEST_MAIN(PlaylistOwnershipTests)
#include "tst_playlist_ownership.moc"

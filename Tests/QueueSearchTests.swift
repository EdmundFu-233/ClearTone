import XCTest
@testable import ClearTone

final class QueueSearchTests: XCTestCase {
    private let song = Song(
        id: "a", title: "冬日", artists: [
            Artist(id: "1", name: "林", alias: ["Winter"]),
            Artist(id: "2", name: "Zoé")
        ], album: Album(id: "7", name: "初雪"), source: .netease
    )

    func testSearchPreservesQueueOrderAndIndividualIdentities() {
        let other = Song(id: "b", title: "春天", artists: [], source: .local)
        let items = [QueueItem(song: song), QueueItem(song: other), QueueItem(song: song)]
        for query in ["冬日", "  WINter  ", "初雪", "zoe\n冬", "林  雪"] {
            XCTAssertEqual(QueueSearch.matches(in: items, query: query), [items[0], items[2]], query)
        }
        XCTAssertEqual(QueueSearch.matches(in: items, query: "春"), [items[1]])
        XCTAssertTrue(QueueSearch.matches(in: items, query: "春 雪").isEmpty)
        XCTAssertEqual(QueueSearch.matches(in: items, query: "  \n\t"), items)
    }
}

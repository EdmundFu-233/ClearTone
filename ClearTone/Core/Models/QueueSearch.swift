import Foundation

/// 只过滤展示，不重建队列。重复加入的同一首歌仍能按各自的 UUID 定位、播放和移除。
enum QueueSearch {
    static func matches(in items: [QueueItem], query: String) -> [QueueItem] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return items }
        return items.filter { item in
            let song = item.song
            return words.allSatisfy { word in
                song.title.localizedStandardContains(word)
                    || song.album?.name.localizedStandardContains(word) == true
                    || song.artists.contains { artist in
                        artist.name.localizedStandardContains(word)
                            || artist.alias.contains { $0.localizedStandardContains(word) }
                    }
            }
        }
    }
}

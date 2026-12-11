import Foundation

/// AppState 歌单写入口的最小依赖。生产实现仍是 NeteaseProvider；
/// 离线测试只实现这七个方法，就能断言无资格操作没有发出任何请求。
public protocol PlaylistWritingProvider: Sendable {
    func createPlaylist(name: String, isPrivate: Bool) async throws -> Playlist
    func deletePlaylist(id: String) async throws
    func updatePlaylistName(id: String, name: String) async throws
    func addSongsToPlaylist(playlistID: String, songIDs: [String]) async throws
    func removeSongsFromPlaylist(playlistID: String, songIDs: [String]) async throws
    func subscribePlaylist(id: String, subscribe: Bool) async throws
    func clearCache() async
}
extension NeteaseProvider: PlaylistWritingProvider {}

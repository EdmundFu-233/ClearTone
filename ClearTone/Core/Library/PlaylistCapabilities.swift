import Foundation

/// 歌单管理 / 收藏能力的唯一判定。
///
/// 管理权只由「当前账号 ID == creator.userId」决定。列表成员身份、昵称、
/// 订阅人数与 `subCount` 都不参与。creator ID 缺失时 fail closed，等待详情刷新。
struct PlaylistCapabilities: Equatable, Sendable {
    let canManage: Bool
    let canSubscribe: Bool
    let canUnsubscribe: Bool

    static let none = PlaylistCapabilities(canManage: false, canSubscribe: false, canUnsubscribe: false)

    static func resolve(
        _ playlist: Playlist,
        currentAccountID: String?,
        canPerformWrite: Bool,
        userListEntry: Playlist? = nil
    ) -> PlaylistCapabilities {
        guard canPerformWrite, playlist.source == .netease else { return .none }
        let creatorID = playlist.creatorID ?? userListEntry?.creatorID
        let isOwn = creatorID != nil && creatorID == currentAccountID
        let isSubscribed = playlist.isSubscribed || (userListEntry?.isSubscribed == true)
        let subscriptionKnown = playlist.subscriptionStateKnown
            || (userListEntry?.subscriptionStateKnown == true)
        return PlaylistCapabilities(
            canManage: isOwn && !playlist.isLikedPlaylist,
            canSubscribe: !isOwn && subscriptionKnown && !isSubscribed,
            canUnsubscribe: !isOwn && subscriptionKnown && isSubscribed
        )
    }
}

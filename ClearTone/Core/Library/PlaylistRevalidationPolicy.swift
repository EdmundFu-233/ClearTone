import Foundation

/// 歌单详情校准的提交判定。
///
/// 上游确认空表（显式 `trackCount:0` / `trackIds:[]`）是有效结果，应清掉旧缓存；
/// 两者都缺字段则可能是一次不完整响应，必须保留缓存等待重试。
enum PlaylistRevalidationPolicy {
    static func shouldReplaceCache(with detail: PlaylistDetail) -> Bool {
        detail.hasTrackManifest
    }
}

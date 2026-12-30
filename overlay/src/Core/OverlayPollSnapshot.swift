import Darwin
import Foundation

/// 用一次 stat 识别原地修改和同名原子替换，避免逐项构造 Foundation 文件属性字典。
struct OverlayFileStamp: Equatable {
    let inode: ino_t
    let size: off_t
    let seconds: Int
    let nanos: Int
    let changeSeconds: Int
    let changeNanos: Int
    let mode: mode_t

    /// 保留宿主同名会话按修改时间排序所需的精度。
    var modificationDate: Date {
        Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1_000_000_000)
    }

    /// 读取路径指向的实际文件；缺失或不可访问时返回空值，由原有业务逻辑判断状态。
    init?(_ path: String) {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        inode = info.st_ino
        size = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanos = info.st_mtimespec.tv_nsec
        changeSeconds = info.st_ctimespec.tv_sec
        changeNanos = info.st_ctimespec.tv_nsec
        mode = info.st_mode
    }
}

/// 单轮刷新依赖的只读快照。仅用于判定是否重新读取，绝不据此归档或清理会话。
final class OverlayPollSnapshot {
    private var files: [String: OverlayFileStamp?] = [:]
    private var presence: [String: mode_t?] = [:]
    private let startedAt = ProcessInfo.processInfo.systemUptime
    var retry = false

    /// 在读取内容之前记下版本，保留缺失路径，下一轮可发现文件创建或读取期间的并发写入。
    @discardableResult
    func watchFile(_ path: String) -> OverlayFileStamp? {
        if let recorded = files[path] { return recorded }
        let stamp = OverlayFileStamp(path)
        files.updateValue(stamp, forKey: path)
        return stamp
    }

    /// 会话数据库只影响存活判断，不让数据库的日常写入触发整表刷新。
    func watchPresence(_ path: String) {
        guard presence[path] == nil else { return }
        presence.updateValue(OverlayFileStamp(path)?.mode, forKey: path)
    }

    /// 只要一个依赖变化即停；定期复核一次以覆盖文件系统异常和瞬时读取失败。
    func needsRefresh() -> Bool {
        if retry || ProcessInfo.processInfo.systemUptime - startedAt >= 30 { return true }
        for (path, stamp) in files where OverlayFileStamp(path) != stamp { return true }
        for (path, mode) in presence where OverlayFileStamp(path)?.mode != mode { return true }
        return false
    }
}

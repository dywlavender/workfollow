import Foundation

struct TaskReminderDeliveryPresentation: Equatable {
    let title: String
    let detail: String
    let needsAttention: Bool

    static func make(usesApple: Bool, appleEnabled: Bool, syncStatus: String,
                     nativeEnabled: Bool, nativeAuthorized: Bool) -> Self {
        if usesApple {
            return .init(title: "Apple 提醒事项", detail: "由 Apple 提醒事项执行到点提醒，WorkFollow 不重复响铃。已写入 Mac；iPhone 接收由 iCloud 完成。", needsAttention: false)
        }
        let local = nativeEnabled && nativeAuthorized
        let syncNeedsAction = appleEnabled && ["授权", "待处理", "待重试", "已移除", "暂停"].contains { syncStatus.contains($0) }
        let reason = local ? "由这台 Mac 的通知提醒。" : "本机通知未开启，当前无法由 WorkFollow 发送到点提醒。"
        return .init(title: local ? "本机通知" : "提醒待处理",
            detail: reason + (appleEnabled ? " Apple 同步：" + syncStatus + "。" : ""),
            needsAttention: !local || syncNeedsAction)
    }
}

import SwiftUI
import UIKit

struct PushSettingsSection: View {
    @Bindable var registration = PushRegistration.shared
    @Environment(\.openURL) private var openURL

    var body: some View {
        Section("知らせ") {
            Toggle("返事待ちを知らせる", isOn: Binding(
                get: { registration.enabled },
                set: { value in Task { await registration.setEnabled(value) } }))
                .accessibilityIdentifier("settings.alerts")
            Text(PushCopy.explanation)
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("push.explanation")
            LabeledContent("iPhone の許可", value: PushCopy.permission(registration.authorization))
                .accessibilityIdentifier("push.permission")
            LabeledContent("サーバー", value: PushCopy.server(registration.configured, checking: registration.checkingStatus))
                .accessibilityIdentifier("push.server")
            if let failure = PushCopy.lastFailure(registration.status?.lastError) {
                Text(failure).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("push.lastError")
            }
            Button("iPhone の通知設定を開く") {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
            }.accessibilityIdentifier("push.openSettings")
            Button("試しに鳴らす") { Task { await registration.sendTest() } }
                .disabled(registration.sendingTest)
                .accessibilityIdentifier("push.test")
            if let message = registration.testMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("push.testResult")
            }
            Picker("通知に出す中身", selection: Binding(
                get: { registration.detail },
                set: { value in Task { await registration.setDetail(value) } })) {
                ForEach(PushDetail.allCases, id: \.self) { detail in
                    Text(detail.title).tag(detail)
                }
            }
                .pickerStyle(.menu)
                .accessibilityIdentifier("push.detail")
            Text(PushCopy.detailExplanation)
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("push.detailExplanation")
            // A transient pending update must not move the menu being used.
            if let notice = registration.settingsNotice {
                Text(notice)
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("push.pending")
                Button("もう一度反映する") { Task { await registration.retrySettings() } }
                    .accessibilityIdentifier("push.retry")
            }
        }
    }
}

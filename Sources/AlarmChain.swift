import AlarmKit
import AppIntents
import Foundation
import SwiftUI

// MARK: - Shared state
//
// Lives on disk, not in memory, because the app is not running between
// alarms. Each intent run reads it fresh.

enum ChainState {
    private static let activeKey = "chain.activeAlarmID"
    private static let countKey = "chain.repeatCount"
    private static let killKey = "chain.killSwitch"

    static var activeAlarmID: UUID? {
        get {
            guard let s = UserDefaults.standard.string(forKey: activeKey) else { return nil }
            return UUID(uuidString: s)
        }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: activeKey) }
    }

    /// How many times this alarm has re-armed. Drives the escape hatch later.
    static var repeatCount: Int {
        get { UserDefaults.standard.integer(forKey: countKey) }
        set { UserDefaults.standard.set(newValue, forKey: countKey) }
    }

    /// TESTING ONLY. While true, Stop does not re-arm.
    /// Leave this ON for your first installs, or you will have to delete the
    /// app to make the alarm stop.
    static var killSwitch: Bool {
        get { UserDefaults.standard.bool(forKey: killKey) }
        set { UserDefaults.standard.set(newValue, forKey: killKey) }
    }
}

// MARK: - Metadata

/// Custom data carried alongside the alarm. Empty for now.
/// Later this holds the surah and ayah so the Live Activity can show them.
struct ReciteMetadata: AlarmMetadata {
    init() {}
}

// MARK: - Scheduling

enum AlarmChain {

    @discardableResult
    static func ensureAuthorized() async -> Bool {
        let manager = AlarmManager.shared
        switch manager.authorizationState {
        case .authorized:
            return true
        case .notDetermined:
            do {
                let state = try await manager.requestAuthorization()
                DebugLog.write("authorization result: \(state)")
                return state == .authorized
            } catch {
                DebugLog.write("authorization request failed: \(error)")
                return false
            }
        case .denied:
            // A denied app silently never rings, which is the worst possible
            // failure mode for an alarm. Surface it in the UI.
            DebugLog.write("authorization DENIED")
            return false
        @unknown default:
            return false
        }
    }

    @discardableResult
    static func schedule(at date: Date, title: String = "Recite to stop") async throws -> UUID {
        let id = UUID()

        let stopButton = AlarmButton(
            text: "Stop",
            textColor: .white,
            systemImageName: "stop.fill"
        )

        let reciteButton = AlarmButton(
            text: "Recite",
            textColor: .white,
            systemImageName: "book.closed"
        )

        let alert = AlarmPresentation.Alert(
            title: LocalizedStringResource(stringLiteral: title),
            stopButton: stopButton,
            secondaryButton: reciteButton,
            secondaryButtonBehavior: .custom
        )

        let attributes = AlarmAttributes(
            presentation: AlarmPresentation(alert: alert),
            metadata: ReciteMetadata(),
            tintColor: Color.green
        )

        let configuration = AlarmManager.AlarmConfiguration<ReciteMetadata>(
            schedule: .fixed(date),
            attributes: attributes,
            stopIntent: StopAndRearmIntent(alarmID: id.uuidString),
            secondaryIntent: ReciteIntent(alarmID: id.uuidString),
            sound: .default
        )

        try await AlarmManager.shared.schedule(id: id, configuration: configuration)

        ChainState.activeAlarmID = id
        DebugLog.write("scheduled \(id.uuidString.prefix(8)) for \(date)")
        return id
    }

    /// Schedule the replacement BEFORE cancelling the old one.
    /// If the new schedule throws and you already cancelled, you are left
    /// with no alarm at all, which is the one failure you cannot recover from
    /// while asleep.
    static func rearm(after seconds: TimeInterval, cancelling oldID: UUID?) async {
        do {
            let newID = try await schedule(at: Date().addingTimeInterval(seconds))
            if let oldID, oldID != newID {
                try? await AlarmManager.shared.cancel(id: oldID)
            }
            ChainState.repeatCount += 1
            DebugLog.write("re-armed, count now \(ChainState.repeatCount)")
        } catch {
            DebugLog.write("re-arm FAILED, keeping old alarm: \(error)")
        }
    }

    /// The only legitimate way out. Called once the recitation passes.
    static func breakChain() async {
        if let id = ChainState.activeAlarmID {
            try? await AlarmManager.shared.cancel(id: id)
        }
        ChainState.activeAlarmID = nil
        ChainState.repeatCount = 0
        DebugLog.write("chain broken")
    }
}

// MARK: - Intents

/// Runs when the system Stop button is tapped, and also when a hardware
/// button dismisses the alert. This is the heart of the design.
struct StopAndRearmIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop alarm"
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "Alarm ID")
    var alarmID: String

    init() {}
    init(alarmID: String) { self.alarmID = alarmID }

    func perform() async throws -> some IntentResult {
        DebugLog.write("STOP tapped for \(alarmID.prefix(8))")
        let old = UUID(uuidString: alarmID)

        if ChainState.killSwitch {
            DebugLog.write("kill switch on, not re-arming")
            if let old { try? await AlarmManager.shared.cancel(id: old) }
            ChainState.activeAlarmID = nil
            return .result()
        }

        await AlarmChain.rearm(after: 60, cancelling: old)

        // Never throw from here. A thrown error can leave the alarm in a
        // state where neither the old nor the new alarm is pending.
        return .result()
    }
}

/// Runs when the custom "Recite" button is tapped. Silences the noise and
/// opens the app. The chain stays armed: it is broken only after the
/// recitation actually passes.
struct ReciteIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Recite"
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .foreground
    static let openAppWhenRun = true
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "Alarm ID")
    var alarmID: String

    init() {}
    init(alarmID: String) { self.alarmID = alarmID }

    @MainActor
    func perform() async throws -> some IntentResult {
        DebugLog.write("RECITE tapped for \(alarmID.prefix(8))")
        if let id = UUID(uuidString: alarmID) {
            try? await AlarmManager.shared.stop(id: id)
        }
        AppRoute.shared.screen = .recite
        return .result()
    }
}

// MARK: - Routing

@MainActor
final class AppRoute: ObservableObject {
    static let shared = AppRoute()
    enum Screen { case home, recite }
    @Published var screen: Screen = .home
}

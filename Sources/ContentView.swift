import SwiftUI

struct ContentView: View {
    @StateObject private var route = AppRoute.shared
    @State private var killSwitch = ChainState.killSwitch
    @State private var status = ""
    @State private var log = ""
    @State private var authorized: Bool?

    var body: some View {
        NavigationStack {
            Form {
                Section("Permission") {
                    HStack {
                        Text("Alarms")
                        Spacer()
                        switch authorized {
                        case .some(true):  Text("allowed").foregroundStyle(.green)
                        case .some(false): Text("DENIED").foregroundStyle(.red)
                        case nil:          Text("unknown").foregroundStyle(.secondary)
                        }
                    }
                    Button("Request permission") {
                        Task { authorized = await AlarmChain.ensureAuthorized() }
                    }
                }

                Section("Step 1: does it ring?") {
                    Button("Ring in 2 minutes") { schedule(seconds: 120) }
                    Button("Ring in 15 seconds") { schedule(seconds: 15) }
                    Text("Lock the phone. Flip the silent switch. Turn on a Focus. It should still ring.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Step 2: the chain") {
                    Toggle("Kill switch", isOn: $killSwitch)
                        .onChange(of: killSwitch) { _, new in
                            ChainState.killSwitch = new
                            DebugLog.write("kill switch -> \(new)")
                        }
                    Text(killSwitch
                         ? "ON. Stop just stops. Safe."
                         : "OFF. Stop re-arms in 60 seconds. You are committed.")
                        .font(.footnote)
                        .foregroundStyle(killSwitch ? Color.secondary : Color.orange)

                    Text("Re-arms so far: \(ChainState.repeatCount)")
                    Button("Break chain now", role: .destructive) {
                        Task { await AlarmChain.breakChain(); refresh() }
                    }
                }

                if route.screen == .recite {
                    Section("Recitation screen") {
                        Text("Placeholder. Step 4 goes here.")
                        Button("Pretend I recited correctly") {
                            Task {
                                await AlarmChain.breakChain()
                                route.screen = .home
                                refresh()
                            }
                        }
                    }
                }

                if !status.isEmpty {
                    Section { Text(status).font(.footnote) }
                }

                Section("Log") {
                    Button("Refresh") { refresh() }
                    Button("Clear") { DebugLog.clear(); refresh() }
                    Text(log)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("Recite Alarm")
            .onAppear { refresh() }
        }
    }

    private func schedule(seconds: TimeInterval) {
        Task {
            guard await AlarmChain.ensureAuthorized() else {
                status = "Not authorized. Settings > Recite > Alarms."
                authorized = false
                return
            }
            authorized = true
            do {
                try await AlarmChain.schedule(at: Date().addingTimeInterval(seconds))
                status = "Scheduled. Lock the phone now."
            } catch {
                status = "Failed: \(error.localizedDescription)"
            }
            refresh()
        }
    }

    private func refresh() {
        log = DebugLog.read()
    }
}

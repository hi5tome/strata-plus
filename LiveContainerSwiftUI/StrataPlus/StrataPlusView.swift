//
//  StrataPlusView.swift
//  Strata+ settings page: Claude connector, tweak updates, game logs.
//

import SwiftUI
import UIKit

struct StrataPlusView: View {
    @ObservedObject var agent = StrataPlusAgent.shared
    @ObservedObject var sync = StrataPlusSync.shared
    @State private var relayDraft = StrataPlusAgent.shared.relayURL
    @State private var newChannel = ""
    @State private var note = ""
    @State private var logNames: [String] = []

    var body: some View {
        Form {
            Section {
                Toggle("Link Strata to Claude", isOn: $agent.enabled)
                TextField("Relay URL (https://strata-relay.….workers.dev)", text: $relayDraft)
                    .keyboardType(.URL).autocapitalization(.none).disableAutocorrection(true)
                    .onSubmit { agent.relayURL = relayDraft }
                if relayDraft != agent.relayURL {
                    Button("Save relay URL") { agent.relayURL = relayDraft }
                }
                HStack { Text("Status"); Spacer(); Text(agent.state).foregroundColor(.secondary).multilineTextAlignment(.trailing).font(.footnote) }
                if !agent.connectorURL.isEmpty {
                    Button {
                        UIPasteboard.general.string = agent.connectorURL; note = "Connector URL copied. Paste it in Claude → Settings → Connectors → Add custom connector."
                    } label: { Label("Copy connector URL for Claude", systemImage: "doc.on.doc") }
                    Button(role: .destructive) {
                        Task { note = await agent.changeKey() }
                    } label: { Label("Make a new key", systemImage: "key") }
                }
                if !agent.lastCommand.isEmpty { HStack { Text("Last command"); Spacer(); Text(agent.lastCommand).foregroundColor(.secondary) } }
            } header: { Text("Claude connector") } footer: {
                Text("With this on, Claude can read Strata's status and logs and run Strata actions for you (update, sign, enable tweaks, launch apps) from any Claude chat. The connector URL contains your private key, so don't share it.")
            }

            Section {
                Toggle("Update tweaks automatically", isOn: $sync.autoSync)
                ForEach(sync.channels) { c in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.name.isEmpty ? c.url : c.name + (c.version.isEmpty ? "" : " · " + c.version)).font(.subheadline.weight(.semibold))
                        Text(c.status).font(.footnote).foregroundColor(.secondary)
                    }
                }
                .onDelete { idx in for i in idx { _ = sync.remove(sync.channels[i].url) } }
                Button {
                    Task { await sync.syncAll() }
                } label: { HStack { Label("Update now", systemImage: "arrow.triangle.2.circlepath"); if sync.syncing { Spacer(); ProgressView() } } }
                .disabled(sync.syncing)
                HStack {
                    TextField("Add channel (version.json URL)", text: $newChannel).keyboardType(.URL).autocapitalization(.none).disableAutocorrection(true)
                    Button("Add") { note = sync.add(newChannel); if note == "Added" { newChannel = "" } }.disabled(newChannel.isEmpty)
                }
            } header: { Text("Tweak updates") } footer: {
                Text("Strata+ checks these when it opens and before a game launches, installs newer versions into your Tweaks folder, and Strata signs them before launch.")
            }

            Section {
                if logNames.isEmpty { Text("No logs yet. Open a game with GameMenu once.").foregroundColor(.secondary) }
                ForEach(logNames, id: \.self) { n in Text(n).font(.footnote) }
                Button {
                    let parts = StrataPlusActions.logFiles().map { f -> String in
                        "===== \(f.deletingPathExtension().lastPathComponent) =====\n" + ((StrataPlusActions.logs(name: f.deletingPathExtension().lastPathComponent, tail: 200) as? String) ?? "")
                    }
                    UIPasteboard.general.string = "\(StrataPlusVersion.display)\n" + parts.joined(separator: "\n\n")
                    note = "All logs copied (paste them to Claude)"
                } label: { Label("Copy all logs", systemImage: "doc.on.clipboard") }
                Button(role: .destructive) {
                    Task { _ = await StrataPlusActions.run("clear_logs", [:]); refreshLogs() }
                } label: { Label("Clear logs", systemImage: "trash") }
            } header: { Text("Game logs") }

            Section {
                ForEach(Array(StrataPlusLog.recent(25).reversed().enumerated()), id: \.offset) { _, l in Text(l).font(.caption2.monospaced()) }
            } header: { Text("Strata+ activity") }

            if !note.isEmpty { Section { Text(note).font(.footnote) } }
            Section { Text("\(StrataPlusVersion.display) by hihellohejo, built on Strata (AGPL-3.0)").font(.footnote).foregroundColor(.secondary) }
        }
        .navigationTitle("Strata+")
        .onAppear { refreshLogs(); relayDraft = agent.relayURL }
    }

    private func refreshLogs() { logNames = StrataPlusActions.logFiles().map { $0.deletingPathExtension().lastPathComponent } }
}

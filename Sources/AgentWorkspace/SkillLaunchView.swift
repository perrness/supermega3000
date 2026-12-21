import SwiftUI

struct SkillLaunchView: View {
    let launch: SkillLaunch
    let insert: (SkillPrompt, String) -> Void
    let copy: (String) -> Void
    let cancel: () -> Void

    @State private var snapshot: LibrarySnapshot?
    @State private var profile: LibraryProfile?
    @State private var query = ""
    @State private var highlighted: LibraryEntry.ID?
    @State private var selected: SkillPrompt?
    @State private var fields: Set<SkillPrompt.IssueField> = []
    @State private var readOnly = false
    @State private var stopAfterPlan = false

    private var matches: [LibraryEntry] {
        let entries = snapshot?.entries.filter { $0.isSkill && $0.matches(query) } ?? []
        guard let profile else { return entries }
        return entries.filter(profile.suggests) + entries.filter { !profile.suggests($0) }
    }

    var body: some View {
        if let recovery = launch.recovery {
            ReviewPromptEditor(
                title: "Skill prompt could not be inserted", text: recovery, chat: nil,
                isCurrent: { true }, editorLabel: "Skill prompt", insert: { _ in }, copy: copy)
        } else if let prompt = launch.selection ?? selected {
            preview(prompt)
        } else {
            picker
        }
    }

    private var picker: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Run Skill").font(.headline)
            destination
            ShortcutSearchField(text: $query, placeholder: "Search skills", handleKey: handleKey)
            ScrollViewReader { scroll in
                ScrollView {
                    if snapshot == nil {
                        ProgressView("Scanning Library…").padding()
                    } else if matches.isEmpty {
                        ContentUnavailableView.search(text: query)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(matches) { entry in
                                Button {
                                    choose(entry)
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text(verbatim: entry.title)
                                        Text(verbatim: "\(entry.source) · \(entry.relativePath)")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(6)
                                    .background(highlighted == entry.id ? Color.accentColor.opacity(0.18) : .clear)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(highlighted == entry.id ? .isSelected : [])
                                .id(entry.id)
                            }
                        }
                    }
                }
                .onChange(of: highlighted) { _, id in
                    if let id { scroll.scrollTo(id) }
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 660, height: 400)
        .task {
            let (reader, checkout, profiles) = (launch.reader, launch.checkout, launch.profiles)
            let (snapshot, profile) = await Task.detached(priority: .utility) {
                (reader.scan(checkout: checkout), checkout.flatMap { try? profiles.profile(for: $0) })
            }.value
            guard !Task.isCancelled else { return }
            self.profile = profile
            self.snapshot = snapshot
            highlighted = matches.first?.id
        }
        .onChange(of: query) { highlighted = matches.first?.id }
    }

    private var destination: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: launch.handoff.chat?.provider?.title ?? "No verified Codex or Copilot terminal")
            Text(verbatim: launch.checkout?.path ?? "No verified checkout")
            Text(verbatim: launch.taskTitle)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
    }

    private func preview(_ prompt: SkillPrompt) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: "\(prompt.entry.title) · \(prompt.entry.source)")
                Text(verbatim: prompt.entry.sourcePath).font(.caption).textSelection(.enabled)
                destination
                if let choice = prompt.workspaceChoice, prompt.entry.title.lowercased() == "orchestrate" {
                    Text("Workspace selection · \(choice)")
                }
                if let fallback = prompt.fallback {
                    Text(verbatim: fallback).font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    Toggle("Read-only", isOn: $readOnly)
                    Toggle("Stop after plan", isOn: $stopAfterPlan)
                }
                if prompt.issue != nil {
                    HStack {
                        Text("Include issue fields")
                        ForEach(SkillPrompt.IssueField.allCases) { field in
                            if prompt.value(for: field)?.isEmpty == false {
                                Toggle(
                                    field.rawValue,
                                    isOn: Binding(
                                        get: { fields.contains(field) },
                                        set: { if $0 { fields.insert(field) } else { fields.remove(field) } }
                                    ))
                            }
                        }
                    }
                }
                ScrollView {
                    Text(
                        verbatim: prompt.render(
                            request: "", fields: fields, readOnly: readOnly, stopAfterPlan: stopAfterPlan)
                    )
                    .font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 75)
            }
            .padding([.horizontal, .top], 20)
            ReviewPromptEditor(
                title: "Run \(prompt.entry.title)", text: "",
                chat: prompt.isCompatible ? launch.handoff.chat : nil,
                isCurrent: launch.handoff.isCurrent,
                editorLabel: "Skill request",
                compose: { request in
                    prompt.render(request: request, fields: fields, readOnly: readOnly, stopAfterPlan: stopAfterPlan)
                }, copyWhenStale: true, insert: { insert(prompt, $0) }, copy: copy)
        }
    }

    private func choose(_ entry: LibraryEntry) {
        guard let snapshot, snapshot.entries.contains(entry) else { return }
        selected = launch.prompt(for: entry, in: snapshot)
    }

    private func handleKey(_ selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
            let current = matches.firstIndex { $0.id == highlighted }
            let direction: WorkspaceCommand.Direction =
                selector == #selector(NSResponder.moveUp(_:)) ? .previous : .next
            highlighted = direction.item(in: matches, current: current)?.id
        case #selector(NSResponder.insertNewline(_:)):
            if let entry = matches.first(where: { $0.id == highlighted }) { choose(entry) }
        case #selector(NSResponder.cancelOperation(_:)): cancel()
        default: return false
        }
        return true
    }
}

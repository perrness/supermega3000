import AppKit
import SwiftUI

struct LibraryCheatSheet: View {
    struct Example {
        let destination: String
        let text: String

        @MainActor
        func copy(to pasteboard: NSPasteboard) -> Bool {
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string)
        }
    }

    struct Topic: Identifiable {
        let title: String
        let route: String
        let steps: [String]
        var example: Example?

        var id: String { title }

        func matches(_ query: String) -> Bool {
            let content = ([title, route] + steps + [example?.destination ?? "", example?.text ?? ""])
                .joined(separator: " ")
            return query.split(whereSeparator: \.isWhitespace).allSatisfy {
                content.localizedStandardContains(String($0))
            }
        }
    }

    private static let menu = WorkspaceCommand.palette.hint

    static let topics: [Topic] = [
        Topic(
            title: "Set up the Library", route: "\(WorkspaceCommand.library.hint) → Project Profile / Maintenance",
            steps: [
                "Choose a preferred client in Project Profile. Pin a skill from its menu and use Suggested skills only to filter Library.",
                "Choose the Git root of a trusted skills checkout. In Maintenance, select the client and preview the installation.",
                "Review paths and conflicts before applying. Start a fresh CLI session and use Scan details to check definitions and links.",
            ]),
        Topic(
            title: "Launch a skill", route: "\(menu) → Run Skill",
            steps: [
                "Start Codex or Copilot in the project terminal. Choose the skill and check the client, checkout and issue fields.",
                "Preview the request. Insert into Chat pastes an editable prompt. Press Return in the CLI when you’re ready to submit.",
            ],
            example: Example(
                destination: "Run Skill request for orchestrate",
                text:
                    "Implement the issue using its acceptance criteria. Reuse this worktree. Verify each criterion, get independent review, and stop before committing."
            )),
        Topic(
            title: "Analyze a project", route: "\(menu) → Analyze Project",
            steps: [
                "Enter a repo-relative scope or leave it blank for the whole checkout. Use Prepare Audit (⇧⌘↩) and review the revision before submitting the read-only project-audit prompt.",
                "After the agent saves the report, choose Import JSON (⌃⌘I) and Import Saved Report. You can also choose a JSON file or paste the report JSON.",
                "Check the report’s coverage and open a citation. Prepare a fresh audit if the checkout changes before you act.",
            ], example: Example(destination: "Analyze Project scope field", text: "Sources/AgentWorkspace")),
        Topic(
            title: "Implement an audit finding", route: "Project Health → Improve Project",
            steps: [
                "Select a finding, exclude unrelated items and fill in Dependencies and Unresolved decisions. Enter None where applicable. Use Generate Plan to review the approach.",
                "Open Shared Repository Change. Enter the Approved proposal and the exact repository-relative write paths, one per line. Approve both and choose Implement… to prepare the prompt.",
                "Check the diff with Review Checkout. When the agent finishes or you cancel, choose Release Implementation.",
            ],
            example: Example(
                destination: "Approved proposal in Shared Repository Change",
                text:
                    "Deduplicate concurrent publish requests for the same post. Add a regression test that verifies the publisher is called once."
            )),
        Topic(
            title: "Run verification checks", route: "\(menu) → Open Verification",
            steps: [
                "With a recipe, preview individual checks with Run Selected, checks for chosen journeys with Run Relevant, or every named check with Run All.",
                "With no recipe, set the working directory to “.” for the repository root and paste a JSON argument array. Use Review Manual Check to preview it.",
                "For individual JUnit results, set the JUnit evidence subfolder before previewing the run. Review the commands and directory, then choose Execute.",
            ],
            example: Example(
                destination: "Verification arguments field (supermega3000)",
                text: #"["make", "test", "TEST_OPTIONS=--no-parallel --force-resolved-versions"]"#)),
        Topic(
            title: "Make a reusable verification recipe", route: "\(menu) → Run Skill → create-verification",
            steps: [
                "Ask for a preview of the user journeys and existing checks. Review the feature map before approving and installing the recipe.",
                "Keep features.json next to the recipe’s SKILL.md and use Refresh recipes in Verification. Use maintain-verification when test commands or journeys change.",
            ],
            example: Example(
                destination: "Run Skill request for create-verification",
                text:
                    "Preview a personal recipe for publishing a post, retrying a failed request, and preventing duplicates. Find existing checks and include prerequisites, expected results, and cleanup."
            )),
        Topic(
            title: "Map acceptance requirements",
            route: "Review (\(WorkspaceCommand.review.hint)) → Guide → Map Requirements",
            steps: [
                "Use the issue criteria or choose Enter Criteria and put one requirement on each line. Submit the prepared prompt and paste the returned JSON into Import Guide.",
                "In Requirements evidence, use Link Test or Journey. For duplicate test names, match the run, command, report and case.",
                "Inspect the evidence before confirming it or flagging it for follow-up. Use Record Playtest for UI observations.",
            ],
            example: Example(
                destination: "Enter Criteria",
                text:
                    "Publishing the same request twice creates one post.\nPublishing two distinct requests creates two posts."
            )),
        Topic(
            title: "Prevent a repeat mistake",
            route: "Review → Select diff lines → \(ContextShortcut.reviewActions.label) → Prevent Recurrence",
            steps: [
                "Fill in Expected behavior and, optionally, a case that must remain valid. Copy or insert the “correct” prompt and submit it in the CLI to get a proposed safeguard.",
                "Keep or reselect the original diff lines in Review. Open Prevention Evidence (the checklist below the diff) and choose Implement Selected Prevention. Specify the safeguard and allowed files before submitting.",
                "Run the check in Verification and compare the result with the original failure.",
            ],
            example: Example(
                destination: "Expected behavior in Prevent Recurrence",
                text: "Publishing the same request twice must create only one post.")),
        Topic(
            title: "Recheck a finding", route: "Project Health → Audit History and Reminders",
            steps: [
                "Choose Re-audit on an improvement or Recheck Finding in history. Open Import Focused JSON and choose Import Saved Report. For Recheck Scope or Recheck Previous Scope, open Import JSON.",
                "Recheck Feature opens Verification. Choose a journey and use Run Relevant to preview its checks.",
                "Run a recipe journey with a captured JUnit case to use Link Observed Check. Confirm the result in Review Resolution after checking coverage.",
                "Reminders prompt you to start a new check. Schedule one from history if you want to revisit the finding.",
            ]),
        Topic(
            title: "Review upstream skill updates", route: "Library → Upstream Updates",
            steps: [
                "Use Open Report to inspect a weekly upstream-report ZIP or a local report.json.",
                "Import a matching review preview generated in a clean personal skills checkout. Use Compare with Mine or View Upstream Diff.",
                "In Mark Reviewed, choose Defer and Done to leave the mapping pending. For an eligible Take, Adapt or Skip decision, use Export Handoff.",
            ]),
    ]

    let searchFocused: FocusState<Bool>.Binding
    @Binding var query: String
    @Binding var expandedTopics: Set<String>

    var body: some View {
        let matches = Self.topics.filter { $0.matches(query) }
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search Cheat Sheet", text: $query)
                    .textFieldStyle(.plain)
                    .focused(searchFocused)
                if !query.isEmpty {
                    Button("Clear Cheat Sheet Search", systemImage: "xmark.circle.fill") {
                        query = ""
                        searchFocused.wrappedValue = true
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            .padding(7)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 7))
            .padding(12)

            Divider()
            if matches.isEmpty {
                ContentUnavailableView.search(text: query)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(matches) { topic in
                            TopicView(
                                topic: topic,
                                expanded: Binding(
                                    get: { expandedTopics.contains(topic.id) },
                                    set: { expanded in
                                        if expanded {
                                            expandedTopics.insert(topic.id)
                                        } else {
                                            expandedTopics.remove(topic.id)
                                        }
                                    }
                                ))
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private struct TopicView: View {
        let topic: Topic
        @Binding var expanded: Bool
        @State private var copyStatus: String?

        var body: some View {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(topic.steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("\(index + 1).").foregroundStyle(.secondary)
                            Text(verbatim: step).fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if let example = topic.example {
                        exampleView(example)
                    }
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: topic.title).font(.callout.weight(.semibold))
                    Text(verbatim: topic.route).font(.caption).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .background(.background.opacity(0.42), in: RoundedRectangle(cornerRadius: 8))
        }

        private func exampleView(_ example: Example) -> some View {
            VStack(alignment: .leading, spacing: 6) {
                Text("Paste into \(example.destination)")
                    .font(.caption.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: example.text)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Copy Example", systemImage: "doc.on.doc") {
                        copyStatus = example.copy(to: .general) ? "Copied" : "Copy failed"
                        if let copyStatus { AccessibilityNotification.Announcement(copyStatus).post() }
                    }
                    .controlSize(.small)
                    if let copyStatus {
                        Text(verbatim: copyStatus).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}

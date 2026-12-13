import SwiftUI

/// Collapsible "Stopped" section at the bottom of the popover: services
/// the user stopped from Manfath, with a way to start them again.
struct StoppedSectionView: View {
    let recipes: [ServiceRecipe]
    let isCollapsed: Bool
    let toggleCollapse: () -> Void
    let onStart: (ServiceRecipe) -> Void
    let onForget: (ServiceRecipe) -> Void
    let onSaveCommand: (ServiceRecipe, String) -> Void

    var body: some View {
        LazyVStack(spacing: 0) {
            header
            if !isCollapsed {
                ForEach(Array(recipes.enumerated()), id: \.element.id) { idx, recipe in
                    StoppedRow(
                        recipe: recipe,
                        onStart: { onStart(recipe) },
                        onForget: { onForget(recipe) },
                        onSaveCommand: { onSaveCommand(recipe, $0) }
                    )
                    if idx < recipes.count - 1 {
                        Rectangle()
                            .fill(Theme.line)
                            .frame(height: 1)
                            .padding(.leading, 14)
                    }
                }
            }
        }
    }

    private var header: some View {
        Button(action: toggleCollapse) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.inkFaint)
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))

                Image(systemName: "pause.circle")
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.inkFaint)

                Text("section.stopped")
                    .font(Theme.monoSize(11))
                    .foregroundStyle(Theme.inkDim)
                    .textCase(.uppercase)
                    .kerning(0.5)

                Text(verbatim: "·")
                    .font(Theme.monoSize(11))
                    .foregroundStyle(Theme.inkFaint)

                Text(verbatim: String(recipes.count))
                    .font(Theme.monoSize(11))
                    .foregroundStyle(Theme.inkFaint)
                    .monospacedDigit()

                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .background(Theme.chromeShade.opacity(0.12))
        }
        .buttonStyle(.plain)
        .hoverFeedback(radius: 0)
    }
}

private struct StoppedRow: View {
    let recipe: ServiceRecipe
    let onStart: () -> Void
    let onForget: () -> Void
    let onSaveCommand: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false
    @State private var isEditing = false
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    private var logURL: URL { ProcessLauncher.logURL(for: recipe) }
    private var hasLog: Bool { FileManager.default.fileExists(atPath: logURL.path) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Text(verbatim: recipe.port.map { String($0) } ?? "—")
                    .font(.system(size: 12.5, design: .monospaced).weight(.semibold))
                    .foregroundStyle(Theme.inkFaint)
                    .monospacedDigit()
                    .frame(width: 60, alignment: .leading)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: recipe.name)
                            .font(Theme.monoSize(12.5))
                            .foregroundStyle(Theme.inkDim)
                        if !recipe.isComplete {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.warning)
                                .help("stopped.incomplete")
                        }
                    }
                    if !isEditing {
                        Text(verbatim: recipe.commandDescription)
                            .font(Theme.monoSize(10.5))
                            .foregroundStyle(Theme.inkFaint)
                            .help(Text(verbatim: recipe.commandDescription))
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)

                Spacer(minLength: 0)

                HStack(spacing: 6) {
                    Pill(icon: "play.fill", title: "stopped.start", accent: Theme.amber, action: startTapped)
                    if recipe.isProcess {
                        Pill(icon: "pencil", title: "stopped.edit", accent: Theme.cyan, action: beginEditing)
                    }
                    if hasLog {
                        Pill(icon: "doc.text", title: "stopped.log", accent: Theme.cyan) {
                            BrowserService.open(url: logURL)
                        }
                    }
                    Pill(icon: "xmark", title: "stopped.forget", accent: Theme.danger, action: onForget)
                }
                .opacity(isEnabled && isHovering ? 1.0 : 0.35)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: isHovering)
            }

            if isEditing {
                editor
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .animation(.easeInOut(duration: 0.2), value: isEditing)
    }

    private var editor: some View {
        HStack(spacing: 6) {
            TextField(text: $draft) { Text(verbatim: "npm run dev") }
                .textFieldStyle(.plain)
                .font(Theme.monoSize(11.5))
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.lineStrong, lineWidth: 1))
                .focused($fieldFocused)
                .onSubmit(save)

            Button("stopped.save", action: save)
                .buttonStyle(.plain)
                .font(Theme.monoSize(11))
                .foregroundStyle(Theme.amber)
                .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)

            Button("stopped.cancel") { isEditing = false }
                .buttonStyle(.plain)
                .font(Theme.monoSize(11))
                .foregroundStyle(Theme.inkDim)
                .keyboardShortcut(.cancelAction)
        }
        .padding(.leading, 72)
    }

    /// An incomplete command would most likely start the wrong thing
    /// (e.g. a bare `node` REPL), so the first tap opens the editor.
    private func startTapped() {
        if recipe.isComplete {
            onStart()
        } else {
            beginEditing()
        }
    }

    private func beginEditing() {
        guard recipe.isProcess else { return }
        draft = recipe.commandDescription
        isEditing = true
        fieldFocused = true
    }

    private func save() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onSaveCommand(trimmed)
        isEditing = false
    }
}

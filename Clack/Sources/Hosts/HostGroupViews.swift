import SwiftUI

/// The host editor's Group row: a menu of the groups in use, None, and New group…
/// (which asks for the name in a small panel). Self-contained so the editor only
/// places it.
struct HostGroupPicker: View {
    @Binding var group: String?
    let groups: [String]
    @State private var naming = false
    @Environment(\.palette) private var p

    /// The groups to offer: those in use, plus this host's own (new, not saved yet).
    private var choices: [String] {
        guard let group, !groups.contains(group) else { return groups }
        return HostSections.sortedNames(groups + [group])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            SectionLabel("Group")
            VStack(alignment: .leading, spacing: Space.s) {
                Menu {
                    Button { group = nil } label: {
                        if group == nil { Label("None", systemImage: "checkmark") } else { Text("None") }
                    }
                    if !choices.isEmpty { Divider() }
                    ForEach(choices, id: \.self) { name in
                        Button { group = name } label: {
                            if name == group { Label(name, systemImage: "checkmark") } else { Text(name) }
                        }
                    }
                    Divider()
                    Button { naming = true } label: { Label("New group\u{2026}", systemImage: "plus") }
                } label: {
                    HStack {
                        Image(systemName: "folder")
                            .foregroundStyle(group == nil ? p.textSecondary.color : p.accent.color)
                        Text(group ?? "None")
                            .font(.body)
                            .foregroundStyle(group == nil ? p.textTertiary.color : p.text.color)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(p.textSecondary.color)
                    }
                    .modifier(FieldWell(focused: false, problem: false))
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Group: " + (group ?? "none"))
                Text("Hosts in a group are listed together under its name on the hosts screen.")
                    .font(.footnote)
                    .foregroundStyle(p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .sheet(isPresented: $naming) {
            GroupNameView(title: "New group", initial: "", existing: groups, confirmTitle: "Add") { name in
                group = name
            }
            .environment(\.palette, p)
            .presentationBackground(p.canvas.color)
        }
    }
}

/// Asks for a group's name: a new group, or renaming one. A panel in the app's style.
struct GroupNameView: View {
    let title: String
    let initial: String
    /// Groups in use: a name matching one (ignoring case) becomes that group.
    let existing: [String]
    let confirmTitle: String
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var loaded = false
    @FocusState private var focus: Field?

    enum Field: Hashable { case name }

    private var normalized: String? { HostSections.normalized(name, existing: existing.filter { $0 != initial }) }

    private var joins: String? {
        guard let normalized, normalized != initial, existing.contains(normalized) else { return nil }
        return normalized
    }

    var body: some View {
        PanelScaffold(title: title, closeLabel: "Cancel", close: { dismiss() }) {
            Button(confirmTitle, action: commit)
                .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                .disabled(normalized == nil)
                .padding(.trailing, Space.s)
        } content: {
            PanelSection("Name") {
                PanelField(label: "Group name", text: $name, placeholder: "e.g. work, homelab", field: Field.name,
                           focus: $focus,
                           hint: joins.map { "There is already a group called \($0): these hosts join it." }
                               ?? "Up to \(HostSections.maxNameLength) characters.",
                           submit: .done) { commit() }
            }
        }
        .task {
            guard !loaded else { return }
            loaded = true
            name = initial
            try? await Task.sleep(nanoseconds: 350_000_000)
            focus = .name
        }
    }

    private func commit() {
        guard let normalized else { return }
        save(normalized)
        dismiss()
    }
}

/// A group's header on the hosts screen: chevron, name, count; tap collapses or
/// expands; its menu renames or deletes the group.
struct HostGroupHeader: View {
    let name: String
    let count: Int
    let collapsed: Bool
    var reordering = false
    let toggle: () -> Void
    let rename: () -> Void
    let delete: () -> Void
    @Environment(\.palette) private var p

    var body: some View {
        HStack(spacing: Space.s) {
            Button(action: toggle) {
                HStack(spacing: Space.s) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(p.textSecondary.color)
                        .rotationEffect(.degrees(collapsed ? 0 : 90))
                        .opacity(reordering ? 0 : 1)
                        .accessibilityHidden(true)
                    SectionLabel(name)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text("\(count)")
                        .font(Typeface.mono(11, .semibold, relativeTo: .caption))
                        .foregroundStyle(p.textTertiary.color)
                        .accessibilityHidden(true)
                    Spacer(minLength: Space.s)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressDimStyle())
            .disabled(reordering)
            .accessibilityLabel("\(name), \(count) \(count == 1 ? "host" : "hosts")")
            .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
            .accessibilityHint(collapsed ? "Shows its hosts" : "Hides its hosts")
            .accessibilityAction(named: "Rename group", rename)
            .accessibilityAction(named: "Delete group", delete)
            if !reordering {
                Menu {
                    Button(action: rename) { Label("Rename group", systemImage: "pencil") }
                    Button(role: .destructive, action: delete) { Label("Delete group", systemImage: "folder.badge.minus") }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(p.textSecondary.color)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .accessibilityLabel("More for group \(name)")
                .padding(.trailing, -Space.m)
            }
        }
        .padding(.top, Space.s)
    }
}

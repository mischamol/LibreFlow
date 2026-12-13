import SwiftUI

/// Settings › Rules of thumb: limits where research gives a direction but not an exact number (docs/RULES.md §5).
/// They live in the analysis page (stored with the data and in backups); the Analysis advice and the running plan
/// both read them there.
struct ThumbView: View {
    @EnvironmentObject var model: AppModel
    @State private var rules: [AppModel.Thumb] = []
    @State private var text: [String: String] = [:]
    @State private var message: String?
    @State private var confirmReset = false
    @FocusState private var editing: Bool

    var body: some View {
        Form {
            Section {
                ForEach(rules) { r in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.label)
                            Text(r.value != r.def ? "\(r.where_) · default \(Self.num(r.def))" : r.where_)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        TextField(Self.num(r.def), text: Binding(get: { text[r.key] ?? "" }, set: { text[r.key] = $0 }))
                            .keyboardType(r.step < 1 || r.min < 0 ? .numbersAndPunctuation : .numberPad)
                            .multilineTextAlignment(.trailing).frame(width: 64).focused($editing)
                        Text(r.unit).font(.caption).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
                    }
                }
            } footer: {
                Text("Every limit here has a source that points the way, but the exact number is LibreFlow's own choice. Change them to suit you: the Analysis advice and the running plan both use them, and they are kept in your backups.")
            }
            if let message { Section { Text(message).foregroundStyle(message == "Saved." || message == "Back to the defaults." ? Color.secondary : Color.red) } }
            Section {
                Button("Back to defaults", role: .destructive) { confirmReset = true }
                    .disabled(rules.allSatisfy { $0.value == $0.def })
            }
        }
        .navigationTitle("Rules of thumb")
        .navigationBarTitleDisplayMode(.inline)
        .syncControls()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Save") { Task { await save() } } }
            ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { editing = false } }
        }
        .confirmationDialog("Set all rules of thumb back to their defaults?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Back to defaults", role: .destructive) { Task { await reset() } }
        }
        .task { if let l = await model.loadThumb() { show(l.rules) } }
    }

    private static func num(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(v) }

    private func show(_ r: [AppModel.Thumb]) {
        rules = r
        text = Dictionary(uniqueKeysWithValues: r.map { ($0.key, Self.num($0.value)) })
    }
    private func save() async {
        editing = false
        var o: [String: Double] = [:]
        for r in rules {
            let t = (text[r.key] ?? "").trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
            if t.isEmpty { o[r.key] = r.def; continue }
            guard let v = Double(t), v >= r.min, v <= r.max else {
                message = "\(r.label): enter a number from \(Self.num(r.min)) to \(Self.num(r.max))."; return
            }
            o[r.key] = v
        }
        guard let l = await model.setThumb(o) else { message = "Could not save."; return }
        if let e = l.error { message = e; return }
        show(l.rules); message = "Saved."
        await model.refreshShoes()
    }
    private func reset() async {
        guard let l = await model.setThumb(nil) else { return }
        show(l.rules); message = "Back to the defaults."
        await model.refreshShoes()
    }
}

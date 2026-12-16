import Charts
import SwiftUI

/// The window you get when you click the Glide app: pick the model, teach Glide things, browse its memory.
struct HomeView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case model = "Model", memory = "Memory", usage = "Usage", phone = "Phone", settings = "Settings"
        var id: String { rawValue }
        var icon: String {
            switch self { case .model: "cpu"; case .memory: "brain.head.profile"; case .usage: "dollarsign.circle"; case .phone: "iphone"; case .settings: "gearshape" }
        }
    }
    @State var tab: Tab = .model
    let client: OpenRouterClient
    @StateObject private var preview = HUDModel()

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Blob(model: preview, fixedLevel: 0.08, fixedState: .listening).frame(width: 34, height: 34)
                    Text("Glide").font(.system(size: 20, weight: .semibold))
                }
                .padding(.bottom, 18).padding(.leading, 4)
                ForEach(Tab.allCases) { t in
                    Button { tab = t } label: {
                        Label(t.rawValue, systemImage: t.icon)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 7).padding(.horizontal, 10)
                            .background(RoundedRectangle(cornerRadius: 8).fill(tab == t ? GlideColor.blue.opacity(0.14) : .clear))
                            .foregroundStyle(tab == t ? GlideColor.blue : .primary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Text("⌃⌥Space start/stop\nEsc Esc stop\nMove the mouse to take over")
                    .font(.caption2).foregroundStyle(.secondary).padding(.leading, 6)
            }
            .padding(16)
            .frame(width: 190)
            .background(Color(nsColor: .underPageBackgroundColor).opacity(0.5))
            Divider()
            Group {
                switch tab {
                case .model: ModelPane()
                case .memory: MemoryPane()
                case .usage: UsagePane()
                case .phone: PhonePane()
                case .settings: SettingsView(client: client)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 780, height: 600)
    }
}

private struct PaneHeader: View {
    let title, subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 22, weight: .semibold))
            Text(subtitle).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ModelPane: View {
    @ObservedObject var s = Settings.shared
    @State private var custom = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                PaneHeader(title: "Model", subtitle: "The AI that looks at your screen and decides what to do. Switch any time: it applies to your next request.")
                ForEach(Settings.modelChoices) { c in
                    let on = s.model == c.id
                    Button { s.model = c.id } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: on ? "largecircle.fill.circle" : "circle")
                                .font(.system(size: 18)).foregroundStyle(on ? GlideColor.blue : .secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    Text(c.name).font(.system(size: 14, weight: .semibold))
                                    if let b = c.badge {
                                        Text(b).font(.system(size: 10, weight: .semibold))
                                            .padding(.horizontal, 7).padding(.vertical, 2)
                                            .background(Capsule().fill(GlideColor.blue.opacity(0.14)))
                                            .foregroundStyle(GlideColor.blue)
                                    }
                                }
                                Text(c.note).font(.system(size: 12)).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 3) {
                                Text(c.cost).font(.system(size: 12, weight: .medium)).monospacedDigit()
                                Text("per task").font(.system(size: 10)).foregroundStyle(.secondary)
                                Text(c.speed).font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                        }
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(on ? GlideColor.blue : Color.primary.opacity(0.08), lineWidth: on ? 2 : 1))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Other OpenRouter model").font(.system(size: 12, weight: .medium))
                    HStack {
                        TextField("e.g. anthropic/claude-opus-5.5", text: $custom)
                            .textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
                            .onSubmit(useCustom)
                        Button("Use", action: useCustom).disabled(custom.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    Text(Settings.modelChoices.contains { $0.id == s.model } ? "Any model that takes images and supports tools works." : "Using: \(s.model)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }
            .padding(24)
        }
    }

    private func useCustom() {
        let t = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        s.model = t; custom = ""
    }
}

struct MemoryPane: View {
    @ObservedObject var memory = Memory.shared
    @State private var draft = ""
    @State private var search = ""
    @State private var editing: Int?
    @State private var editText = ""
    @State private var confirmClear = false
    @State private var flash: String?

    private var shown: [Memory.Note] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return memory.notes.sorted { $0.updated > $1.updated }.filter { q.isEmpty || $0.text.lowercased().contains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PaneHeader(title: "Memory", subtitle: "Short notes Glide keeps about you, so it knows what you mean. It adds its own as it learns; you can teach it too.")

            VStack(alignment: .leading, spacing: 8) {
                Text("Teach Glide something").font(.system(size: 13, weight: .semibold))
                HStack(alignment: .top) {
                    TextField("e.g. “Hyrum” means Hyrum Hurst  •  I use Chrome, not Safari  •  “the CRM” is Adaptive AI", text: $draft, axis: .vertical)
                        .lineLimit(1...3).textFieldStyle(.roundedBorder)
                        .onSubmit(add)
                    Button("Remember", action: add).keyboardShortcut(.return, modifiers: .command)
                        .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                HStack {
                    Text("\(draft.count)/\(Memory.maxChars) characters").font(.caption2).foregroundStyle(draft.count > Memory.maxChars ? .red : .secondary)
                    if let flash { Text(flash).font(.caption2).foregroundStyle(GlideColor.blue) }
                }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12).fill(GlideColor.blue.opacity(0.07)))

            HStack {
                Text("Library").font(.system(size: 13, weight: .semibold))
                Text("\(memory.notes.count) of \(Memory.maxNotes)").font(.caption).foregroundStyle(.secondary)
                ProgressView(value: Double(memory.notes.count), total: Double(Memory.maxNotes)).frame(width: 80)
                Spacer()
                TextField("Search", text: $search).textFieldStyle(.roundedBorder).frame(width: 170)
            }

            if memory.notes.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "brain.head.profile").font(.system(size: 30)).foregroundStyle(.tertiary)
                    Text("Nothing yet").font(.headline)
                    Text("Glide saves a note when you correct it or explain what you mean.\nOr teach it something above.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(shown) { n in row(n) }
                        if shown.isEmpty { Text("No notes match “\(search)”.").font(.caption).foregroundStyle(.secondary).padding() }
                    }
                }
                HStack {
                    Text("When full, the note unused for longest is dropped. Notes stay on this Mac.").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Button("Forget everything", role: .destructive) { confirmClear = true }
                        .confirmationDialog("Forget all \(memory.notes.count) notes?", isPresented: $confirmClear) {
                            Button("Forget everything", role: .destructive) { memory.clear() }
                        } message: { Text("Glide will start learning about you from scratch. This can't be undone.") }
                }
            }
            AppNotesSection()
        }
        .padding(24)
    }

    @ViewBuilder private func row(_ n: Memory.Note) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: n.byUser == true ? "person.fill" : "sparkles")
                .font(.system(size: 11)).foregroundStyle(n.byUser == true ? GlideColor.blue : .purple)
                .frame(width: 16).padding(.top, 2)
                .help(n.byUser == true ? "You taught this" : "Glide learned this")
            if editing == n.id {
                TextField("", text: $editText, axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(1...4)
                    .onSubmit { save(n) }
                Button("Save") { save(n) }
                Button("Cancel") { editing = nil }
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Text(n.text).font(.system(size: 13)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Text("\(n.byUser == true ? "You taught this" : "Glide learned this") · \(n.updated.formatted(.relative(presentation: .named)))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Button { editing = n.id; editText = n.text } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).help("Edit")
                Button { _ = memory.forget(n.id) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary).help("Forget this")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.07)))
    }

    private func add() {
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        _ = memory.remember(t, byUser: true)
        draft = ""
        flash = "Saved. Glide will use it from your next request."
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { flash = nil }
    }

    private func save(_ n: Memory.Note) {
        _ = memory.remember(editText, replaces: n.id, byUser: true)
        editing = nil
    }
}

struct UsagePane: View {
    @ObservedObject var sp = Spending.shared
    @ObservedObject var s = Settings.shared

    private struct Bar: Identifiable { let id: String; let date: Date; let kind: String; let usd: Double }
    private var bars: [Bar] {
        (0..<14).reversed().flatMap { i -> [Bar] in
            let date = Calendar.current.startOfDay(for: Date().addingTimeInterval(-Double(i) * 86400))
            let d = sp.days[Spending.key(date)] ?? Spending.Day()
            let k = Spending.key(date)
            return [Bar(id: k + "a", date: date, kind: "AI", usd: d.ai), Bar(id: k + "v", date: date, kind: "Voice", usd: d.voice)]
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PaneHeader(title: "Usage", subtitle: "What Glide has cost you. AI = the model working your screen; Voice = Whisper listening plus spoken replies.")

                HStack(spacing: 10) {
                    stat("Today", sp.last(1))
                    stat("Last 7 days", sp.last(7))
                    stat("This month", sp.thisMonth)
                    stat("All time", sp.allTime)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Last 14 days").font(.system(size: 13, weight: .semibold))
                    Chart(bars) { b in
                        BarMark(x: .value("Day", b.date, unit: .day), y: .value("USD", b.usd))
                            .foregroundStyle(by: .value("Kind", b.kind))
                            .cornerRadius(3)
                    }
                    .chartForegroundStyleScale(["AI": GlideColor.blue, "Voice": GlideColor.sky])
                    .chartYAxis { AxisMarks { v in AxisGridLine(); AxisValueLabel { if let d = v.as(Double.self) { Text(Spending.money(d)) } } } }
                    .chartXAxis { AxisMarks(values: .stride(by: .day, count: 2)) { _ in AxisValueLabel(format: .dateTime.month(.abbreviated).day()) } }
                    .frame(height: 150)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))

                let month = sp.thisMonth
                if !month.byModel.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("This month by model").font(.system(size: 13, weight: .semibold))
                        ForEach(month.byModel.sorted { $0.value > $1.value }, id: \.key) { m, c in
                            HStack {
                                Text(Settings.modelChoices.first { $0.id == m }?.name ?? m).font(.system(size: 12))
                                if m == s.model { Text("current").font(.system(size: 10)).foregroundStyle(GlideColor.blue) }
                                Spacer()
                                Text(Spending.money(c)).font(.system(size: 12, weight: .medium)).monospacedDigit()
                            }
                            ProgressView(value: c, total: max(month.total, 0.000001)).tint(GlideColor.blue)
                        }
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Your OpenRouter key").font(.system(size: 13, weight: .semibold))
                        Spacer()
                        Button { sp.refreshAccount() } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless).help("Refresh")
                    }
                    if let a = sp.account {
                        HStack(spacing: 18) {
                            mini("Today", a.daily); mini("This week", a.weekly); mini("This month", a.monthly); mini("Total", a.total)
                        }
                        if let limit = a.limit, let left = a.remaining {
                            ProgressView(value: min(limit, max(0, limit - left)), total: limit).tint(left < limit * 0.15 ? .red : GlideColor.blue)
                            Text("\(Spending.money(left)) left of your \(Spending.money(limit)) limit").font(.caption).foregroundStyle(.secondary)
                        }
                        Text("Straight from OpenRouter, so it also counts anything else using this key. Updated \(a.fetched.formatted(.relative(presentation: .named))).")
                            .font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Text(sp.accountError ?? "Loading…").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))

                Text("Glide's own counts started \(sp.since.formatted(date: .abbreviated, time: .omitted)). Earlier spending only shows in the OpenRouter totals.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(24)
        }
        .onAppear { sp.refreshAccount() }
    }

    private func stat(_ title: String, _ d: Spending.Day) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            Text(Spending.money(d.total)).font(.system(size: 20, weight: .semibold)).monospacedDigit()
                .minimumScaleFactor(0.6).lineLimit(1)
            Text(d.requests == 0 ? "no requests" : "\(d.requests) request\(d.requests == 1 ? "" : "s") · \(Spending.money(d.total / Double(d.requests))) each")
                .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private func mini(_ title: String, _ v: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(Spending.money(v)).font(.system(size: 14, weight: .semibold)).monospacedDigit()
        }
    }
}


/// What Glide learned about how each app or website works (one small book per app). You can read and delete it.
struct AppNotesSection: View {
    @State private var books: [AppMemory.Book] = []
    @State private var open = false

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            if books.isEmpty {
                Text("Nothing yet. When Glide works out how to do something in an app (a hidden menu, the right tab), it keeps a one-line note so it's faster next time.")
                    .font(.caption).foregroundStyle(.secondary).padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(books, id: \.key) { b in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(b.key).font(.system(size: 12, weight: .semibold))
                                    Spacer()
                                    Button("Forget this app") { AppMemory.shared.clear(b.key); reload() }.buttonStyle(.borderless).font(.caption)
                                }
                                ForEach(b.notes, id: \.id) { n in
                                    HStack(alignment: .top) {
                                        Text(n.auto == true ? "↻" : "✦").foregroundStyle(.purple).help(n.auto == true ? "The steps used last time" : "Glide's note")
                                        Text(n.text).font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                        Spacer()
                                        Button { _ = AppMemory.shared.forget(n.id, key: b.key); reload() } label: { Image(systemName: "trash") }
                                            .buttonStyle(.borderless).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        } label: {
            Text("How apps work (\(books.reduce(0) { $0 + $1.notes.count }) notes in \(books.count) apps)").font(.system(size: 13, weight: .semibold))
        }
        .onAppear(perform: reload)
        .onChange(of: open) { _, _ in reload() }
    }

    private func reload() { books = AppMemory.shared.all() }
}

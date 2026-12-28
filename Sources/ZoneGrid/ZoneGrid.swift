import SwiftUI
import AppKit

// ZoneGrid: menu bar timezone planner.
// Click an hour in any city's strip; see the matching time in every saved city,
// plus a 24-hour strip per city (green = work hours, yellow = awake, gray = night).
//
// Build:  swiftc -parse-as-library -O ZoneGrid.swift -o ZoneGrid
// Run:    ./ZoneGrid &        (needs macOS 13+ and the Xcode command line tools)

@main
struct ZoneGridApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Settings { EmptyView() }   // no windows; the UI lives in the status item's popover
    }
}

/// Menu bar icon: left click toggles the planner, right click (or ctrl-click) shows a Quit menu.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = Model()
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu bar only, no Dock icon.
        NSApplication.shared.setActivationPolicy(.accessory)

        let host = NSHostingController(rootView: ContentView().environmentObject(model))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.behavior = .transient

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "clock", accessibilityDescription: "ZoneGrid")
            button.target = self
            button.action = #selector(clicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    @objc private func quit() { NSApplication.shared.terminate(nil) }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            popover.performClose(nil)
            let menu = NSMenu()
            menu.autoenablesItems = false

            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
            let info = NSMenuItem(title: "Version \(version)", action: nil, keyEquivalent: "")
            info.isEnabled = false
            info.attributedTitle = NSAttributedString(
                string: "Version \(version)",
                attributes: [.font: NSFont.systemFont(ofSize: 10),
                             .foregroundColor: NSColor.secondaryLabelColor])
            menu.addItem(info)
            menu.addItem(.separator())

            // Custom selector (not NSApplication.terminate) so macOS adds no automatic icon;
            // empty key equivalent so no shortcut is shown.
            menu.addItem(withTitle: "Quit ZoneGrid", action: #selector(quit), keyEquivalent: "")
            statusItem.menu = menu
            sender.performClick(nil)   // show the menu under the icon
            statusItem.menu = nil      // restore custom click handling
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            model.resetToNow()
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

final class Model: ObservableObject {
    @Published var zoneIDs: [String] {
        didSet { UserDefaults.standard.set(zoneIDs, forKey: "zoneIDs") }
    }
    @Published var homeID: String {
        didSet { UserDefaults.standard.set(homeID, forKey: "homeID") }
    }
    var rowStep: CGFloat = 44   // measured row height + spacing, used for drag reordering
    @Published var minutes: Double = 14 * 60   // chosen HOME time, minutes since midnight

    /// Unit converter fields (text as typed). Cleared each time the popover opens.
    @Published var celsius = ""
    @Published var fahrenheit = ""
    @Published var inches = ""
    @Published var centimeters = ""

    /// Current time for the "now" marker; changes once a minute.
    @Published var now = Date()
    private var clock: Timer?

    private let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }()

    init() {
        zoneIDs = UserDefaults.standard.stringArray(forKey: "zoneIDs")
            ?? ["America/New_York", "Europe/London"]
        homeID = UserDefaults.standard.string(forKey: "homeID") ?? TimeZone.current.identifier
        zoneIDs.removeAll { $0 == homeID }
        clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let date = Date()
            // Publish only on a new minute, to avoid redrawing every second.
            if Int(date.timeIntervalSince1970 / 60) != Int(self.now.timeIntervalSince1970 / 60) {
                self.now = date
            }
        }
    }

    var home: TimeZone { TimeZone(identifier: homeID) ?? .current }

    /// The city whose clock the typed time / clicked hour refers to. nil = follow home.
    @Published var refID: String?

    /// Falls back to home if the chosen city was removed.
    var effectiveRefID: String {
        if let r = refID, r == homeID || zoneIDs.contains(r) { return r }
        return homeID
    }
    var ref: TimeZone { TimeZone(identifier: effectiveRefID) ?? home }

    /// Switch the reference city, keeping the same instant selected (its time-of-day is
    /// re-expressed in the new city's clock).
    func setRef(_ id: String) {
        let instant = selected
        refID = id
        let c = cal(ref).dateComponents([.hour, .minute], from: instant)
        minutes = Double((c.hour ?? 0) * 60 + (c.minute ?? 0))
    }

    /// Make `id` the home city; the previous home becomes a regular, removable city.
    func setHome(_ id: String) {
        guard id != homeID else { return }
        let old = homeID
        zoneIDs.removeAll { $0 == id }
        if !zoneIDs.contains(old) { zoneIDs.insert(old, at: 0) }
        homeID = id
    }

    var startOfDay: Date { cal(ref).startOfDay(for: Date()) }
    var selected: Date { refDate(minutes: minutes) }

    /// Wall-clock time `minutes` after midnight in the reference city, today. Built from calendar
    /// components (not seconds) so it stays correct on 23/25-hour DST transition days.
    func refDate(minutes: Double) -> Date {
        let m = Int(minutes)
        return cal(ref).date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date())
            ?? startOfDay.addingTimeInterval(minutes * 60)
    }

    func setNow() {
        let c = cal(ref).dateComponents([.hour, .minute], from: Date())
        let m = Double((c.hour ?? 0) * 60 + (c.minute ?? 0))
        minutes = m
    }

    /// State on every open: the current time, expressed in the home city's clock.
    func resetToNow() {
        now = Date()
        refID = nil
        setNow()
        celsius = ""; fahrenheit = ""; inches = ""; centimeters = ""
    }

    /// Parses "14:30", "9:05", "1430", "930" or "14" into minutes since midnight.
    static func parseTime(_ text: String) -> Double? {
        let t = text.trimmingCharacters(in: .whitespaces)
        var h: Int?, mi = 0
        if t.contains(":") {
            let p = t.split(separator: ":", omittingEmptySubsequences: false)
            guard p.count == 2, let a = Int(p[0]), let b = Int(p[1]) else { return nil }
            h = a; mi = b
        } else if let n = Int(t), t.count <= 4 {
            if t.count <= 2 { h = n } else { h = n / 100; mi = n % 100 }
        }
        guard let hh = h, (0..<24).contains(hh), (0..<60).contains(mi) else { return nil }
        return Double(hh * 60 + mi)
    }

    /// Parses a typed number, accepting "," as the decimal separator.
    static func parseNumber(_ text: String) -> Double? {
        Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
    }

    /// Formats a converted value: up to 2 decimals, no trailing zeros.
    static func formatNumber(_ v: Double) -> String {
        var s = String(format: "%.2f", v)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s == "-0" ? "0" : s
    }

    /// Two-way conversion: editing one side fills the other (blank if not a number).
    func convert(_ text: String, _ f: (Double) -> Double) -> String {
        Model.parseNumber(text).map { Model.formatNumber(f($0)) } ?? ""
    }

    func cal(_ tz: TimeZone) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = tz
        return c
    }

    func timeString(_ d: Date, _ tz: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = tz
        f.dateFormat = "HH:mm"
        return f.string(from: d)
    }

    func name(_ tz: TimeZone) -> String {
        let id = tz.identifier
        return (id.split(separator: "/").last.map(String.init) ?? id)
            .replacingOccurrences(of: "_", with: " ")
    }

    /// Whole days the city's calendar date differs from the local date at `d`.
    func dayOffset(_ d: Date, _ tz: TimeZone) -> Int {
        let a = cal(ref).dateComponents([.year, .month, .day], from: d)
        let b = cal(tz).dateComponents([.year, .month, .day], from: d)
        guard let da = utc.date(from: a), let db = utc.date(from: b) else { return 0 }
        return Int((db.timeIntervalSince(da) / 86400).rounded())
    }

    func offsetLabel(_ tz: TimeZone) -> String {
        let secs = tz.secondsFromGMT(for: selected) - ref.secondsFromGMT(for: selected)
        guard secs != 0 else { return "" }
        let a = abs(secs) / 60
        let sign = secs < 0 ? "-" : "+"
        return a % 60 == 0 ? "\(sign)\(a / 60)" : String(format: "%@%d:%02d", sign, a / 60, a % 60)
    }
}

struct ContentView: View {
    @EnvironmentObject var m: Model
    @State private var query = ""
    @State private var adding = false
    @FocusState private var searchFocused: Bool
    @State private var editingTime = false
    @State private var timeText = ""
    @FocusState private var timeFocused: Bool

    func commitTime() {
        if let v = Model.parseTime(timeText) { m.minutes = v }
        editingTime = false
    }

    var matches: [String] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard q.count >= 2 else { return [] }
        return TimeZone.knownTimeZoneIdentifiers
            .filter { $0.lowercased().replacingOccurrences(of: "_", with: " ").contains(q) }
            .filter { !m.zoneIDs.contains($0) && $0 != m.homeID }
            .prefix(6).map { $0 }
    }

    /// A pair of linked fields: typing in either one updates the other.
    @ViewBuilder
    func converter(_ left: Binding<String>, _ leftUnit: String,
                   _ right: Binding<String>, _ rightUnit: String,
                   toRight: @escaping (Double) -> Double,
                   toLeft: @escaping (Double) -> Double) -> some View {
        HStack(spacing: 4) {
            TextField("0", text: Binding(get: { left.wrappedValue }, set: {
                left.wrappedValue = $0
                right.wrappedValue = m.convert($0, toRight)
            }))
            .textFieldStyle(.roundedBorder).frame(width: 70).multilineTextAlignment(.trailing)
            Text(leftUnit).foregroundStyle(.secondary)
            Text("=").foregroundStyle(.secondary)
            TextField("0", text: Binding(get: { right.wrappedValue }, set: {
                right.wrappedValue = $0
                left.wrappedValue = m.convert($0, toLeft)
            }))
            .textFieldStyle(.roundedBorder).frame(width: 70).multilineTextAlignment(.trailing)
            Text(rightUnit).foregroundStyle(.secondary)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("When it's")
                if editingTime {
                    TextField("HH:mm", text: $timeText)
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospacedDigit())
                        .frame(width: 70)
                        .focused($timeFocused)
                        .onSubmit { commitTime() }
                        .onExitCommand { editingTime = false }
                        .onChange(of: timeFocused) { focused in
                            if !focused { editingTime = false }
                        }
                } else {
                    Text(m.timeString(m.selected, m.ref))
                        .font(.body.monospacedDigit())
                        .underline(pattern: .dot)
                        .help("Click to type a time (click an hour below to reset)")
                        .onTapGesture {
                            timeText = m.timeString(m.selected, m.ref)
                            editingTime = true
                            timeFocused = true
                        }
                }
                Text("in").foregroundStyle(.secondary)
                Menu {
                    ForEach([m.homeID] + m.zoneIDs, id: \.self) { id in
                        Button {
                            m.setRef(id)
                        } label: {
                            if id == m.effectiveRefID {
                                Label(m.name(TimeZone(identifier: id) ?? .current), systemImage: "checkmark")
                            } else {
                                Text(m.name(TimeZone(identifier: id) ?? .current))
                            }
                        }
                    }
                } label: {
                    Text(m.name(m.ref)).underline(pattern: .dot)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Choose which city the time refers to")
                Spacer()
                Text("UTC \(m.timeString(m.selected, TimeZone(identifier: "UTC")!))")
                    .font(.body.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("Now") { m.setNow() }
                Button {
                    adding.toggle()
                    query = ""
                    if adding { searchFocused = true }
                } label: {
                    Image(systemName: adding ? "minus" : "plus")
                }
                .buttonStyle(.borderless)
                .help(adding ? "Hide add city" : "Add city")
            }

            CityRow(tz: m.home, isHome: true)
            ForEach(m.zoneIDs, id: \.self) { id in
                if let tz = TimeZone(identifier: id) {
                    CityRow(tz: tz, isHome: false)
                }
            }

            Divider()
            HStack(spacing: 8) {
                converter($m.celsius, "°C", $m.fahrenheit, "°F",
                          toRight: { $0 * 9 / 5 + 32 }, toLeft: { ($0 - 32) * 5 / 9 })
                Spacer().frame(width: 20)
                converter($m.inches, "in", $m.centimeters, "cm",
                          toRight: { $0 * 2.54 }, toLeft: { $0 / 2.54 })
                Spacer()
            }

            if adding {
                Divider()
                TextField("Add city (e.g. Tokyo, Madrid, New York)", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                ForEach(matches, id: \.self) { id in
                    Button(id.replacingOccurrences(of: "_", with: " ")) {
                        m.zoneIDs.append(id)
                        query = ""
                        adding = false
                    }.buttonStyle(.link)
                }
            }
        }
        .padding(14)
        .frame(width: 820)
    }
}

struct CityRow: View {
    @EnvironmentObject var m: Model
    let tz: TimeZone
    let isHome: Bool
    @State private var dragStart: Int?
    @State private var dragY: CGFloat = 0

    var subtitle: String {
        let isRef = tz.identifier == m.effectiveRefID
        let parts = [isHome ? "home" : nil, isRef ? "selected" : nil,
                     isRef ? nil : m.offsetLabel(tz)].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let off = m.dayOffset(m.selected, tz)
        HStack(spacing: 8) {
            ZStack {
                if !isHome {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
                    DragHandle(onChanged: reorderChanged, onEnded: reorderEnded)
                }
            }
            .frame(width: 24, height: 30)
            VStack(alignment: .leading, spacing: 0) {
                Text(m.name(tz)).font(.system(size: 13, weight: .semibold))
                Text(subtitle)
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(width: 90, alignment: .leading)

            VStack(alignment: .trailing, spacing: 0) {
                Text(m.timeString(m.selected, tz)).font(.system(size: 15, weight: .bold).monospacedDigit())
                Text(off == 0 ? " " : (off > 0 ? "+\(off) day" : "\(off) day"))
                    .font(.caption2).foregroundStyle(.orange)
            }
            .frame(width: 60, alignment: .trailing)

            HStack(spacing: 1) {
                ForEach(0..<24, id: \.self) { h in strip(h) }
            }

            if !isHome {
                Button { m.setHome(tz.identifier) } label: { Image(systemName: "house") }
                    .buttonStyle(.borderless)
                    .help("Set as home")
                Button {
                    m.zoneIDs.removeAll { $0 == tz.identifier }
                } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.borderless)
                    .help("Remove")
            } else {
                Image(systemName: "house.fill").foregroundStyle(.secondary)
                Color.clear.frame(width: 16, height: 1)
            }
        }
        .background(GeometryReader { g in
            Color.clear.onAppear { m.rowStep = g.size.height + 10 }
        })
        .offset(y: dragY)
        .zIndex(dragStart == nil ? 0 : 1)
    }

    /// Live drag-to-reorder: the row follows the cursor, neighbours shift as it passes them.
    /// Only indices within `zoneIDs` are reachable, so the home row always stays first.
    /// `t` is the vertical distance dragged (positive = down).
    func reorderChanged(_ t: CGFloat) {
        guard let cur = m.zoneIDs.firstIndex(of: tz.identifier) else { return }
        let start = dragStart ?? cur
        dragStart = start
        let target = min(max(start + Int((t / m.rowStep).rounded()), 0), m.zoneIDs.count - 1)
        var idx = cur
        if target != cur {
            m.zoneIDs.move(fromOffsets: [cur], toOffset: target > cur ? target + 1 : target)
            idx = target
        }
        dragY = t - CGFloat(idx - start) * m.rowStep
    }

    func reorderEnded() {
        withAnimation(.easeOut(duration: 0.15)) { dragY = 0 }
        dragStart = nil
    }

    @ViewBuilder
    func strip(_ h: Int) -> some View {
        let d = m.refDate(minutes: Double(h) * 60)
        let c = m.cal(tz)
        let hr = c.component(.hour, from: d)
        let label = "\(hr)"
        let color: Color = (9..<18).contains(hr) ? .green.opacity(0.35)
            : ((7..<9).contains(hr) || (18..<22).contains(hr)) ? .yellow.opacity(0.25)
            : .gray.opacity(0.25)
        let selected = h == Int(m.minutes / 60)
        let newDay = hr == 0 && h > 0
        // Columns are hours of the reference city's day, so locate "now" on that clock.
        let nowParts = m.cal(m.ref).dateComponents([.hour, .minute], from: m.now)
        let nowX: CGFloat? = h == nowParts.hour ? CGFloat(nowParts.minute ?? 0) / 60 * 20 : nil
        Text(label)
            .font(.system(size: 10).monospacedDigit())
            .frame(width: 20, height: 26)
            .background(color)
            .overlay(RoundedRectangle(cornerRadius: 3)
                .stroke(selected ? Color.primary : .clear, lineWidth: 2))
            .overlay(alignment: .leading) {
                // Day boundary: divider where this city's calendar date changes.
                if newDay {
                    Rectangle().fill(Color.primary.opacity(0.7)).frame(width: 2)
                }
            }
            .overlay(alignment: .leading) {
                // Current time: a blue line, placed within the hour by the minute.
                if let x = nowX {
                    Rectangle().fill(Color.blue).frame(width: 2).offset(x: x - 1)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { m.minutes = Double(h * 60) }
    }
}

/// AppKit drag handle. SwiftUI's DragGesture did not fire inside the status-item popover,
/// so this reads mouse events directly and reports the vertical drag distance.
struct DragHandle: NSViewRepresentable {
    var onChanged: (CGFloat) -> Void
    var onEnded: () -> Void

    func makeNSView(context: Context) -> HandleView {
        let v = HandleView()
        v.onChanged = onChanged
        v.onEnded = onEnded
        return v
    }

    func updateNSView(_ v: HandleView, context: Context) {
        v.onChanged = onChanged
        v.onEnded = onEnded
    }

    final class HandleView: NSView {
        var onChanged: (CGFloat) -> Void = { _ in }
        var onEnded: () -> Void = {}
        private var startY: CGFloat = 0

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

        override func mouseDown(with event: NSEvent) { startY = NSEvent.mouseLocation.y }
        override func mouseDragged(with event: NSEvent) {
            onChanged(startY - NSEvent.mouseLocation.y)   // screen y points up; down = positive
        }
        override func mouseUp(with event: NSEvent) { onEnded() }
    }
}

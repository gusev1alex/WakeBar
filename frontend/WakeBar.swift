import SwiftUI
import AppKit
import ServiceManagement
import Combine

struct PowerPolicy: Codable, Equatable, Sendable {
    var ac = false
    var battery = false
    subscript(_ source: PowerSource) -> Bool {
        get { source == .ac ? ac : battery }
        set { if source == .ac { ac = newValue } else { battery = newValue } }
    }
}

enum PowerSource: String, CaseIterable, Identifiable, Sendable {
    case ac, battery
    var id: String { rawValue }
    var title: String { self == .ac ? "От сети" : "От батареи" }
}

enum SleepMode: String, Sendable {
    case lid, idle
    var title: String { self == .lid ? "При закрытии крышки" : "При бездействии" }
    var displayTitle: String {
        self == .lid ? "При закрытии\nкрышки" : "При\nбездействии"
    }
    var icon: String { self == .lid ? "laptopcomputer" : "moon.zzz" }
    var description: String { self == .lid ? "Не спать при закрытии крышки" : "Не спать и не выключать экран при бездействии" }
}

struct WakeEvent: Codable, Equatable, Identifiable, Sendable {
    var timestamp: Int64
    var owner: String
    var cancelable: Bool
    var id: String { "\(timestamp):\(owner)" }
    var date: Date { Date(timeIntervalSince1970: Double(timestamp)) }
}

struct BackendState: Codable, Equatable, Sendable {
    var connected = false
    var power = "unknown"
    var lid = PowerPolicy()
    var idle = PowerPolicy()
    var wakes: [WakeEvent] = []
    var message = "Подключение к помощнику…"
}

struct BackendError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum Backend {
    static func run(_ arguments: [String]) async throws -> BackendState {
        guard let executable = Bundle.main.url(forAuxiliaryExecutable: "wakebarctl") else {
            throw BackendError(message: "Не найден wakebarctl. Переустановите WakeBar из комплекта.")
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let process = Process()
                    process.executableURL = executable
                    process.arguments = arguments
                    let output = Pipe()
                    let error = Pipe()
                    process.standardOutput = output
                    process.standardError = error
                    // Both pipes are drained concurrently: even lengthy error output cannot stall a child.
                    try process.run()
                    final class Capture: @unchecked Sendable { var bytes = Data() }
                    let capture = Capture()
                    let group = DispatchGroup()
                    group.enter()
                    DispatchQueue.global(qos: .utility).async {
                        capture.bytes = error.fileHandleForReading.readDataToEndOfFile()
                        group.leave()
                    }
                    let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout)
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    timeout.cancel()
                    group.wait()
                    if process.terminationStatus != 0 {
                        let detail = String(data: capture.bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        throw BackendError(message: detail.isEmpty ? "Помощник не ответил. Попробуйте снова." : detail)
                    }
                    continuation.resume(returning: try JSONDecoder().decode(BackendState.self, from: data))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

@MainActor final class WakeController: ObservableObject {
    @Published private(set) var state = BackendState()
    @Published private(set) var busy = false
    @Published var error: String?
    @Published var loginStatus: SMAppService.Status = .notRegistered
    @Published var settingsShown = false
    @Published var sources: Set<PowerSource> = [.ac]
    @Published var anchor = nextQuarter()
    @Published var quarter = 0.0
    @Published private(set) var wakeTimeText = wakeClockString(nextQuarter())
    @Published private(set) var manualWakeDate: Date?
    @Published private(set) var usesManualTime = false
    @Published private(set) var wakeInputProblem: String?
    @Published private(set) var batteryPercentage: Int?
    @Published private(set) var uiScalePercent: Int = 100
    @Published private(set) var calendarDay = Calendar.current.startOfDay(for: Date())
    private var clockNow = Date()
    private var refreshInFlight = false
    private var mutationGeneration = 0
    private var consecutiveRefreshFailures = 0
    let demo = ProcessInfo.processInfo.arguments.contains("--demo")
    private var firstRefresh = true

    var uiScale: CGFloat { WakeScale.factor(uiScalePercent) }

    init() {
        uiScalePercent = demo ? 100 : WakeScale.validated(UserDefaults.standard.object(forKey: WakeScale.defaultsKey) as? Int ?? 100)
        if demo {
            let power = ProcessInfo.processInfo.arguments.contains("--demo-battery") ? "battery" : "ac"
            state = .init(connected: true, power: power, lid: .init(ac: true, battery: false), idle: .init(ac: false, battery: true), wakes: [.init(timestamp: Int64(Date().addingTimeInterval(3600).timeIntervalSince1970), owner: "WakeBar", cancelable: true)], message: "Демонстрация")
            batteryPercentage = 76
        }
        updateWakeValidation()
    }

    func setUIScale(_ percent: Int) {
        let newValue = WakeScale.validated(percent)
        guard uiScalePercent != newValue else { return }
        uiScalePercent = newValue
        if !demo { UserDefaults.standard.set(newValue, forKey: WakeScale.defaultsKey) }
    }

    func start() async {
        if firstRefresh {
            firstRefresh = false
            updateLoginStatus()
            if !demo && !UserDefaults.standard.bool(forKey: "wakebar.loginConfigured") {
                UserDefaults.standard.set(true, forKey: "wakebar.loginConfigured")
                if loginStatus == .notRegistered || loginStatus == .notFound { setLogin(true) }
            }
        }
        await refresh()
    }

    private func publishState(_ candidate: BackendState) {
        // Canonical ordering avoids a repaint when events are merely reordered.
        var normalized = candidate
        normalized.wakes.sort { $0.timestamp == $1.timestamp ? $0.owner < $1.owner : $0.timestamp < $1.timestamp }
        if state != normalized { state = normalized }
    }

    func refresh() async {
        guard !busy, !refreshInFlight, !demo else { return }
        refreshInFlight = true
        let generation = mutationGeneration
        defer { refreshInFlight = false }
        let battery = BatteryInfo.currentPercentage()
        if battery != batteryPercentage { batteryPercentage = battery }
        do {
            let current = try await Backend.run(["status"])
            // A user command may have completed while status was in flight.
            guard generation == mutationGeneration, !busy else { return }
            consecutiveRefreshFailures = 0
            publishState(current)
        } catch {
            guard generation == mutationGeneration, !busy else { return }
            // Ignore one transient transport failure, then show a real loss of connection.
            consecutiveRefreshFailures += 1
            guard !state.connected || consecutiveRefreshFailures >= 2 else { return }
            var unavailable = state
            unavailable.connected = false
            unavailable.message = error.localizedDescription
            publishState(unavailable)
        }
    }

    func toggle(_ mode: SleepMode, sources: Set<PowerSource>, enable: Bool) async {
        guard !busy, state.connected, !sources.isEmpty else { return }
        if demo {
            for source in sources {
                switch mode { case .lid: state.lid[source] = enable; case .idle: state.idle[source] = enable }
            }
            return
        }
        mutationGeneration &+= 1
        busy = true; error = nil
        defer { busy = false }
        var latest = state
        do {
            for source in PowerSource.allCases where sources.contains(source) {
                latest = try await Backend.run(["set", mode.rawValue, source.rawValue, enable ? "true" : "false"])
            }
            publishState(latest)
        } catch {
            self.error = error.localizedDescription
            publishState((try? await Backend.run(["status"])) ?? latest)
        }
    }

    var selectedWakeDate: Date? {
        usesManualTime ? manualWakeDate : anchor.addingTimeInterval(quarter * 900)
    }

    private func currentWakeInputProblem() -> String? {
        if usesManualTime && WakeClockTime(wakeTimeText) == nil {
            return "Введите ЧЧ:ММ (00:00–23:59)."
        }
        guard let date = selectedWakeDate else { return "Не удалось определить ближайшую дату." }
        if date.timeIntervalSince(clockNow) < 20 {
            return "Время прошло или осталось меньше 20 секунд. Выберите новое."
        }
        return nil
    }

    private func updateWakeValidation() {
        let problem = currentWakeInputProblem()
        if wakeInputProblem != problem { wakeInputProblem = problem }
        let today = Calendar.current.startOfDay(for: clockNow)
        if calendarDay != today { calendarDay = today }
    }

    func resetWakePickerIfNeeded() {
        clockNow = Date()
        let newAnchor = nextQuarter(clockNow)
        if usesManualTime {
            // Keep the user's text and exact selected day, even when the popover is reopened.
            anchor = newAnchor
            if let date = manualWakeDate { quarter = min(95, max(0, (date.timeIntervalSince(anchor) / 900).rounded())) }
        } else {
            anchor = newAnchor
            quarter = 0
            wakeTimeText = wakeClockString(anchor)
        }
        updateWakeValidation()
    }

    func chooseQuarter(_ value: Double) {
        clockNow = Date()
        quarter = value
        usesManualTime = false
        manualWakeDate = nil
        wakeTimeText = wakeClockString(anchor.addingTimeInterval(quarter * 900))
        updateWakeValidation()
    }

    func enterWakeTime(_ text: String) {
        clockNow = Date()
        wakeTimeText = text
        usesManualTime = true
        manualWakeDate = WakeClockTime(text)?.nextOccurrence(after: clockNow)
        if let date = manualWakeDate { quarter = min(95, max(0, (date.timeIntervalSince(anchor) / 900).rounded())) }
        updateWakeValidation()
    }

    // Polling this clock does not republish a Date every five seconds.
    func tickClock() { clockNow = Date(); updateWakeValidation() }

    func schedule(_ date: Date) async {
        guard !busy, state.connected else { return }
        guard date.timeIntervalSinceNow >= 20 else { error = "Выберите время не ближе чем через 20 секунд."; return }
        let seconds = Int64(date.timeIntervalSince1970)
        if demo {
            if !state.wakes.contains(where: { $0.timestamp == seconds }) {
                state.wakes.append(.init(timestamp: seconds, owner: "WakeBar", cancelable: true))
            }
            return
        }
        await mutate(["schedule", String(seconds)])
    }

    func cancel(_ event: WakeEvent) async {
        guard !busy, state.connected, event.cancelable else { return }
        if demo { state.wakes.removeAll { $0 == event }; return }
        await mutate(["cancel", String(event.timestamp)])
    }

    private func mutate(_ args: [String]) async {
        mutationGeneration &+= 1
        busy = true; error = nil
        defer { busy = false }
        do { publishState(try await Backend.run(args)) }
        catch {
            self.error = error.localizedDescription
            if let current = try? await Backend.run(["status"]) { publishState(current) }
        }
    }

    func openInstaller() {
        guard !demo else { return }
        if let url = Bundle.main.url(forResource: "Install Helper", withExtension: "command") {
            if !NSWorkspace.shared.open(url) { error = "Не удалось открыть установщик. Откройте установщик помощника из комплекта." }
        } else { error = "Откройте установщик помощника Install Helper.command из комплекта WakeBar." }
    }

    func openUninstaller() {
        guard !demo else { return }
        if let url = Bundle.main.url(forResource: "Uninstall Helper", withExtension: "command") {
            if !NSWorkspace.shared.open(url) { error = "Не удалось открыть программу удаления помощника." }
        } else { error = "Откройте Uninstall Helper.command из комплекта WakeBar." }
    }

    func updateLoginStatus() {
        let current = SMAppService.mainApp.status
        if current != loginStatus { loginStatus = current }
    }
    func setLogin(_ enabled: Bool) {
        if demo { loginStatus = enabled ? .enabled : .notRegistered; return }
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch { self.error = error.localizedDescription }
        updateLoginStatus()
    }
}

private func dateDayLabel(_ date: Date) -> String {
    let cal = Calendar.current
    if cal.isDateInToday(date) { return "Сегодня" }
    if cal.isDateInTomorrow(date) { return "Завтра" }
    let formatter = DateFormatter(); formatter.locale = Locale(identifier: "ru_RU"); formatter.dateFormat = "d MMMM"
    return formatter.string(from: date)
}

private func dateLabel(_ date: Date) -> String {
    let time = DateFormatter(); time.locale = Locale(identifier: "ru_RU"); time.dateFormat = "HH:mm"
    return "\(dateDayLabel(date)), \(time.string(from: date))"
}

// A single fixed grid controls the menu's interior, avoiding compression
// of the two equally sized mode columns by the native checkbox labels.
private struct WakeLayout {
    let scale: CGFloat
    func pt(_ value: CGFloat) -> CGFloat { value * scale }
    func font(_ value: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(size: pt(value), weight: weight, design: design)
    }
    var modeWidth: CGFloat { pt(112) }
    var sourceWidth: CGFloat { pt(104) }
    var columnGap: CGFloat { pt(8) }
    var circleSize: CGFloat { pt(62) }
    var horizontalPadding: CGFloat { pt(16) }
    var panelWidth: CGFloat { modeWidth * 2 + sourceWidth + columnGap * 2 + horizontalPadding * 2 }
    var controlSize: ControlSize { scale < 0.9 ? .mini : scale > 1.1 ? .regular : .small }
}

/// The fixed intrinsic content size is conveyed to the persistent AppKit popover
/// only when it actually changes, instead of rebuilding a new menu on every poll.
private struct WakePanelSize: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}

/// A continuous-looking rail with discrete quarter-hour selection. Unlike the
/// system tick-mark slider it has a solid neutral rail and no wallpaper bloom.
private struct WakeRail: View {
    @Binding var value: Double
    let layout: WakeLayout
    let palette: WakeContrast
    let valueDescription: String
    @FocusState private var focused: Bool

    var body: some View {
        let thumb = layout.pt(15)
        let railHeight = layout.pt(5)
        GeometryReader { proxy in
            let width = proxy.size.width
            let offset = WakeSliderMath.xOffset(for: value, width: width, thumb: thumb)
            ZStack(alignment: .leading) {
                Capsule().fill(palette.track)
                    .frame(height: railHeight)
                    .padding(.horizontal, thumb / 2)
                if offset > 0 {
                    Capsule().fill(Color.accentColor)
                        .frame(width: offset, height: railHeight)
                        .padding(.leading, thumb / 2)
                }
                Circle().fill(Color.accentColor)
                    .overlay(Circle().strokeBorder(palette.primary, lineWidth: layout.pt(1.5)))
                    .frame(width: thumb, height: thumb)
                    .offset(x: offset)
            }
            .frame(width: width, height: proxy.size.height, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                focused = true
                setValue(WakeSliderMath.value(for: drag.location.x, width: width, thumb: thumb))
            })
        }
        .frame(height: layout.pt(23))
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .overlay {
            if focused {
                RoundedRectangle(cornerRadius: layout.pt(7))
                    .strokeBorder(palette.boundary, lineWidth: layout.pt(1))
                    .overlay(RoundedRectangle(cornerRadius: layout.pt(7))
                        .strokeBorder(Color.accentColor, lineWidth: layout.pt(0.7)))
                    .allowsHitTesting(false)
            }
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .downArrow, .upArrow, .home, .end]) { key in
            switch key.key {
            case .leftArrow, .downArrow: setValue(value - 1)
            case .rightArrow, .upArrow: setValue(value + 1)
            case .home: setValue(WakeSliderMath.minimum)
            case .end: setValue(WakeSliderMath.maximum)
            default: return .ignored
            }
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Быстрый выбор времени пробуждения")
        .accessibilityValue(valueDescription)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: setValue(value + 1)
            case .decrement: setValue(value - 1)
            @unknown default: break
            }
        }
    }

    private func setValue(_ raw: Double) {
        let newValue = WakeSliderMath.clampedStep(raw)
        if value != newValue { value = newValue }
    }
}

private struct WakeTimeField: View {
    @Binding var text: String
    let layout: WakeLayout
    let palette: WakeContrast
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: layout.pt(6))
        TextField("ЧЧ:ММ", text: $text)
            .textFieldStyle(.plain)
            .font(layout.font(13, weight: .semibold, design: .monospaced))
            .foregroundStyle(palette.primary)
            .multilineTextAlignment(.center)
            .focused($focused)
            .focusEffectDisabled()
            .padding(.horizontal, layout.pt(5))
            .frame(width: layout.pt(69), height: layout.pt(25))
            .background(palette.surface, in: shape)
            .overlay {
                shape.strokeBorder(palette.boundary, lineWidth: layout.pt(focused ? 1.4 : 0.9))
                    .allowsHitTesting(false)
            }
            .overlay {
                if focused {
                    shape.strokeBorder(Color.accentColor, lineWidth: layout.pt(1.8))
                        .padding(layout.pt(2))
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel("Точное время пробуждения в 24-часовом формате ЧЧ:ММ")
    }
}

struct SleepCircle: View {
    let mode: SleepMode
    let policy: PowerPolicy
    let sources: Set<PowerSource>
    let enabled: Bool
    let scale: CGFloat
    let palette: WakeContrast
    let action: (Bool) -> Void
    private var layout: WakeLayout { WakeLayout(scale: scale) }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var selectedCount: Int { sources.filter { policy[$0] }.count }
    private var allOn: Bool { !sources.isEmpty && selectedCount == sources.count }
    private var mixed: Bool { selectedCount > 0 && !allOn }
    private var value: String { sources.isEmpty ? "Не выбрано" : allOn ? "Включено" : mixed ? "Частично" : "Выключено" }

    var body: some View {
        Button { action(!allOn) } label: {
            VStack(spacing: layout.pt(5)) {
                ZStack {
                    // Only the background participates in Liquid Glass.
                    // The icon and status sit on independent, opaque foreground layers.
                    Circle()
                        .fill(.clear)
                         .frame(width: layout.circleSize, height: layout.circleSize)
                        .glassEffect(
                            (allOn || mixed) ? .regular.tint(.accentColor.opacity(0.22)).interactive() : .regular.interactive(),
                            in: Circle()
                        )
                        .zIndex(0)
                    Image(systemName: mode.icon)
                        .font(layout.font(26, weight: .medium))
                        .foregroundStyle(palette.primary)
                        .zIndex(1)
                    if allOn || mixed {
                        ZStack {
                            Circle().fill(Color.accentColor)
                            Image(systemName: allOn ? "checkmark" : "minus")
                                .font(layout.font(9, weight: .bold))
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.22), radius: 0.6)
                        }
                        .frame(width: layout.pt(18), height: layout.pt(18))
                        .overlay(Circle().strokeBorder(.primary.opacity(0.16), lineWidth: 0.5))
                        .padding(layout.pt(3))
                        .frame(width: layout.circleSize, height: layout.circleSize, alignment: .topTrailing)
                        .allowsHitTesting(false)
                        .transition(.scale.combined(with: .opacity))
                        .zIndex(2)
                    }
                }
                // Independent layers make the system glass unable to tint the badge.
                 .frame(width: layout.circleSize, height: layout.circleSize)
                VStack(spacing: layout.pt(2)) {
                    Text("Не спать")
                        .font(layout.font(13, weight: .semibold))
                        .foregroundStyle(palette.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(mode.displayTitle)
                        .font(layout.font(11))
                        .foregroundStyle(palette.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
            }
            .frame(width: layout.modeWidth)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled || sources.isEmpty)
        .accessibilityLabel(mode.description)
        .accessibilityValue(value)
        .help("\(mode.description). \(value)")
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: selectedCount)
    }
}

struct WakeBarPanel: View {
    @ObservedObject var controller: WakeController
    var constrainedScale: CGFloat? = nil
    var onSizeChange: ((CGSize) -> Void)? = nil
    private var layout: WakeLayout { WakeLayout(scale: constrainedScale ?? controller.uiScale) }
    private var sources: Set<PowerSource> { controller.sources }
    private var anchor: Date { controller.anchor }
    private var quarter: Double { controller.quarter }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var schemeContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @FocusState private var gearFocused: Bool
    private var palette: WakeContrast {
        WakeContrast(dark: colorScheme == .dark, increased: schemeContrast == .increased || reduceTransparency)
    }

    private var wakeDate: Date? { controller.selectedWakeDate }
    private var editable: Bool { controller.state.connected && !controller.busy }
    private var powerTitle: String {
        switch controller.state.power {
        case "ac": return "Питание от сети"
        case "battery":
            return "Питание от батареи · " + (controller.batteryPercentage.map { "\($0)%" } ?? "—")
        default: return "Питание неизвестно"
        }
    }
    private var powerIcon: String {
        switch controller.state.power {
        case "ac": return "bolt.fill"
        case "battery": return BatteryInfo.symbol(for: controller.batteryPercentage)
        default: return "circle.dashed"
        }
    }
    private let titleDateFormatter: DateFormatter = {
        let f = DateFormatter(); f.locale = .init(identifier: "ru_RU"); f.dateFormat = "HH:mm"; return f
    }()

    private func sourceBinding(_ source: PowerSource) -> Binding<Bool> {
        Binding(get: { sources.contains(source) }, set: { value in
            if value { controller.sources.insert(source) } else { controller.sources.remove(source) }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: layout.pt(10)) {
            header
            if controller.settingsShown { settings }
            else {
                if !controller.state.connected { connectionNotice }
                controls
                wakePicker
                if !controller.state.wakes.isEmpty { wakeList }
            }
            if let error = controller.error { errorBanner(error) }
        }
        .font(layout.font(12))
        .foregroundStyle(palette.primary)
        .controlSize(layout.controlSize)
        .padding(.horizontal, layout.horizontalPadding)
        .padding(.vertical, layout.pt(11))
        .frame(width: layout.panelWidth)
        .fixedSize(horizontal: true, vertical: true)
        // The native popover already owns the system menu material. Do not
        // overlay a heavy dark scrim except at the user's accessibility request.
        .background {
            if palette.increased {
                RoundedRectangle(cornerRadius: layout.pt(11)).fill(palette.panelTint)
            }
        }
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: WakePanelSize.self, value: proxy.size)
            }
        }
        .onPreferenceChange(WakePanelSize.self) { size in
            if size.width > 0 && size.height > 0 { onSizeChange?(size) }
        }
    }

    private var header: some View {
        HStack(spacing: layout.pt(7)) {
            Image(systemName: "moon.stars")
                .font(layout.font(18, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: layout.pt(2)) {
                Text("WakeBar").font(layout.font(14, weight: .semibold))
                HStack(spacing: layout.pt(3)) {
                    Image(systemName: powerIcon)
                    Text(powerTitle)
                }.font(layout.font(10)).foregroundStyle(palette.secondary)
            }
            Spacer()
            if controller.busy { ProgressView().controlSize(layout.controlSize).accessibilityLabel("Обновление") }
            Button {
                controller.updateLoginStatus()
                controller.settingsShown.toggle()
            } label: {
                Image(systemName: controller.settingsShown ? "chevron.backward" : "gearshape")
                    .font(layout.font(14, weight: .medium))
                    .frame(width: layout.pt(27), height: layout.pt(27))
                    .glassEffect(.regular.interactive(), in: Circle())
                    .overlay {
                        if gearFocused {
                            Circle().strokeBorder(palette.boundary, lineWidth: layout.pt(0.9))
                                .allowsHitTesting(false)
                        }
                    }
            }
            .buttonStyle(.plain)
            .focused($gearFocused)
            .focusEffectDisabled()
            .accessibilityLabel(controller.settingsShown ? "Назад" : "Настройки")
            .help(controller.settingsShown ? "Назад" : "Настройки")
        }
    }

    private var connectionNotice: some View {
        VStack(alignment: .leading, spacing: layout.pt(4)) {
            Label("Помощник недоступен", systemImage: "exclamationmark.circle")
                .font(layout.font(13, weight: .semibold))
            Text("Установите помощник из комплекта. Настройки питания остаются без изменений.")
                .font(layout.font(11)).foregroundStyle(palette.secondary)
            HStack {
                Button("Установить помощник…") { controller.openInstaller() }.buttonStyle(.borderless)
                Spacer()
                Button("Проверить") { Task { await controller.refresh() } }.buttonStyle(.link)
                    .disabled(controller.busy)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
        .padding(layout.pt(7))
        .background(palette.surface, in: RoundedRectangle(cornerRadius: layout.pt(8)))
    }

    private var controls: some View {
        VStack(spacing: layout.pt(4)) {
            HStack(alignment: .top, spacing: layout.columnGap) {
                SleepCircle(mode: .lid, policy: controller.state.lid, sources: sources, enabled: editable, scale: layout.scale, palette: palette) { enable in
                    Task { await controller.toggle(.lid, sources: sources, enable: enable) }
                }
                VStack(alignment: .leading, spacing: layout.pt(6)) {
                    Toggle("От сети", isOn: sourceBinding(.ac))
                        .toggleStyle(.checkbox)
                        .fixedSize(horizontal: true, vertical: false)
                    Toggle("От батареи", isOn: sourceBinding(.battery))
                        .toggleStyle(.checkbox)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .font(layout.font(11, weight: .semibold))
                .controlSize(layout.controlSize)
                // Keep the combined center of the two checkboxes aligned
                // with the circles' center line at the selected scale.
                .frame(width: layout.sourceWidth, height: layout.circleSize, alignment: .center)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Источники питания")
                SleepCircle(mode: .idle, policy: controller.state.idle, sources: sources, enabled: editable, scale: layout.scale, palette: palette) { enable in
                    Task { await controller.toggle(.idle, sources: sources, enable: enable) }
                }
            }
            if sources.isEmpty { Text("Выберите хотя бы один источник питания.").font(layout.font(10)).foregroundStyle(palette.secondary) }
        }
    }

    private var wakePicker: some View {
        VStack(alignment: .leading, spacing: layout.pt(6)) {
            HStack(alignment: .center, spacing: layout.pt(6)) {
                Label("Пробуждение", systemImage: "alarm")
                    .font(layout.font(13, weight: .semibold))
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: layout.pt(5))
                if let date = wakeDate {
                    Text(dateDayLabel(date))
                        .font(layout.font(11, weight: .medium))
                        .foregroundStyle(palette.primary)
                        .lineLimit(1)
                        .accessibilityLabel("Дата пробуждения: \(dateDayLabel(date))")
                }
                WakeTimeField(
                    text: Binding(get: { controller.wakeTimeText }, set: { controller.enterWakeTime($0) }),
                    layout: layout,
                    palette: palette
                )
            }
            WakeRail(
                value: Binding(get: { controller.quarter }, set: { controller.chooseQuarter($0) }),
                layout: layout,
                palette: palette,
                valueDescription: wakeDate.map(dateLabel) ?? "Время не задано"
            )
            HStack {
                Text(titleDateFormatter.string(from: anchor))
                Spacer()
                Text("+24 ч")
            }.font(layout.font(10)).foregroundStyle(palette.secondary)
            if let problem = controller.wakeInputProblem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .font(layout.font(10)).foregroundStyle(palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(problem)
            }
            Button {
                guard let selected = wakeDate, selected.timeIntervalSinceNow >= 20 else {
                    controller.tickClock()
                    return
                }
                Task { await controller.schedule(selected) }
            } label: {
                Label("Установить Wake Up", systemImage: "alarm.badge.plus")
                    .font(layout.font(13, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, layout.pt(2))
            }.buttonStyle(.glassProminent)
              .disabled(!editable || controller.wakeInputProblem != nil)
        }
    }

    private var wakeList: some View {
        VStack(alignment: .leading, spacing: layout.pt(5)) {
            Rectangle().fill(palette.separator).frame(height: layout.pt(0.8))
            HStack {
                Text("Запланировано").font(layout.font(13, weight: .semibold))
                Spacer()
                Text("\(controller.state.wakes.count)").font(layout.font(11, design: .monospaced)).foregroundStyle(palette.secondary)
            }
            ScrollView {
                VStack(spacing: layout.pt(4)) {
                    ForEach(controller.state.wakes.sorted { $0.timestamp < $1.timestamp }) { event in
                        HStack(spacing: layout.pt(7)) {
                            Image(systemName: event.cancelable ? "alarm" : "clock")
                                .foregroundStyle(event.cancelable ? Color.accentColor : palette.secondary)
                            VStack(alignment: .leading, spacing: layout.pt(2)) {
                                Text(dateLabel(event.date)).font(layout.font(13, weight: .medium)).monospacedDigit()
                                Text(event.cancelable ? "WakeBar" : event.owner.isEmpty ? "Системное событие" : event.owner)
                                    .font(layout.font(10)).foregroundStyle(palette.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            if event.cancelable {
                                Button { Task { await controller.cancel(event) } } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(palette.secondary)
                                        .font(layout.font(15))
                                }.buttonStyle(.plain).disabled(!editable)
                                  .accessibilityLabel("Отменить пробуждение \(dateLabel(event.date))")
                                  .help("Отменить пробуждение")
                            } else {
                                Image(systemName: "lock").font(layout.font(11)).foregroundStyle(palette.secondary)
                                    .help("Событие macOS или другого приложения; не изменяется WakeBar")
                            }
                        }.padding(.horizontal, layout.pt(8)).padding(.vertical, layout.pt(5))
                            .background(palette.surface, in: RoundedRectangle(cornerRadius: layout.pt(8)))
                    }
                }
            }.frame(height: min(CGFloat(controller.state.wakes.count) * layout.pt(39), layout.pt(117)))
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: layout.pt(9)) {
            Text("Настройки").font(layout.font(15, weight: .semibold))
            VStack(alignment: .leading, spacing: layout.pt(4)) {
                Text("Масштаб интерфейса").font(layout.font(12, weight: .semibold))
                Picker("Масштаб интерфейса", selection: Binding(
                    get: { controller.uiScalePercent },
                    set: { controller.setUIScale($0) }
                )) {
                    ForEach(WakeScale.options, id: \.self) { percent in
                        Text("\(percent)%").tag(percent)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .font(layout.font(11))
                .accessibilityLabel("Масштаб интерфейса")
            }
            Toggle("Запускать при входе", isOn: Binding(get: {
                controller.loginStatus == .enabled || controller.loginStatus == .requiresApproval
            }, set: { controller.setLogin($0) }))
                .toggleStyle(.switch).controlSize(layout.controlSize)
            if controller.loginStatus == .requiresApproval {
                Text("Разрешите WakeBar в «Системные настройки → Основные → Объекты входа». ")
                    .font(layout.font(11)).foregroundStyle(palette.secondary)
                Button("Открыть настройки входа") { SMAppService.openSystemSettingsLoginItems() }.buttonStyle(.link)
            }
            Rectangle().fill(palette.separator).frame(height: layout.pt(0.8))
            Label(controller.state.connected ? "Помощник подключён" : "Помощник недоступен", systemImage: controller.state.connected ? "checkmark.circle.fill" : "exclamationmark.circle")
                .font(layout.font(13)).foregroundStyle(controller.state.connected ? palette.success : palette.secondary)
            if !controller.state.message.isEmpty { Text(controller.state.message).font(layout.font(11)).foregroundStyle(palette.secondary) }
            Text("Режим бездействия сохраняет Mac и дисплей активными, пока включён для текущего источника питания. Обычная автоматическая блокировка после отключения экрана не срабатывает. Ручная блокировка и системные политики остаются в силе. Режим закрытой крышки может также запрещать сон при бездействии.")
                .font(layout.font(11)).foregroundStyle(palette.secondary).fixedSize(horizontal: false, vertical: true)
            Label {
                Text("При закрытой крышке Mac продолжает работать и может перегреться в сумке. При работе от батареи следите за зарядом и температурой.")
                    .foregroundStyle(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(palette.warning)
            }.font(layout.font(11))
            Text("Пробуждение — однократное, ползунок с шагом 15 минут; точное время можно вводить вручную. Включение после выключения зависит от модели и питания.")
                .font(layout.font(11)).foregroundStyle(palette.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Обновить состояние") { Task { await controller.refresh() } }.disabled(controller.busy)
            if !controller.state.connected { Button("Установить помощник…") { controller.openInstaller() } }
            else {
                Button("Обновить помощник…") { controller.openInstaller() }
                Button("Удалить помощник…") { controller.openUninstaller() }.foregroundStyle(palette.secondary)
            }
            Rectangle().fill(palette.separator).frame(height: layout.pt(0.8))
            Button(role: .destructive) { NSApplication.shared.terminate(nil) } label: {
                Label("Выйти из WakeBar", systemImage: "power")
            }.buttonStyle(.borderless)
            Text("Выход закрывает меню. Правила помощника и запланированные пробуждения сохраняются.")
                .font(layout.font(10)).foregroundStyle(palette.secondary)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(palette.warning)
            Text(message).font(layout.font(11)).textSelection(.enabled)
            Spacer(minLength: layout.pt(3))
            Button { controller.error = nil } label: { Image(systemName: "xmark").font(layout.font(11)) }
                .buttonStyle(.plain).accessibilityLabel("Скрыть ошибку")
        }.padding(layout.pt(7)).background(palette.surface, in: RoundedRectangle(cornerRadius: layout.pt(7)))
    }
}

/// Pure sizing policy. The chosen preference is respected unless the status
/// item's screen is genuinely too narrow. Very tall content scrolls instead
/// of being clipped. The host viewport and AppKit content size share this value.
struct WakePopoverMetrics: Equatable {
    let scale: CGFloat
    let size: CGSize
    let needsScroll: Bool
}

enum WakePopoverSizing {
    static func effectiveScale(requested: CGFloat, availableWidth: CGFloat) -> CGFloat {
        min(requested, max(0.25, floor(max(1, availableWidth - 24)) / WakeLayout(scale: 1).panelWidth))
    }

    static func metrics(scale: CGFloat, ideal: CGSize, available: CGSize) -> WakePopoverMetrics {
        let maxWidth = floor(max(1, available.width - 24))
        let maxHeight = floor(max(1, available.height - 32))
        let width = min(maxWidth, ceil(max(1, ideal.width)))
        let height = min(maxHeight, ceil(max(1, ideal.height)))
        return WakePopoverMetrics(scale: scale, size: CGSize(width: width, height: height),
                                  needsScroll: ideal.height > height + 0.5)
    }
}

@MainActor final class WakePopoverViewport: ObservableObject {
    @Published private(set) var metrics = WakePopoverMetrics(scale: 1, size: CGSize(width: 376, height: 360), needsScroll: false)
    func update(_ newValue: WakePopoverMetrics) {
        if metrics != newValue { metrics = newValue }
    }
}

private struct WakePopoverRoot: View {
    @ObservedObject var controller: WakeController
    @ObservedObject var viewport: WakePopoverViewport
    let onIdealSizeChange: (CGSize) -> Void

    var body: some View {
        let fit = viewport.metrics
        // This is a fixed viewport around a naturally sized vertical panel,
        // not a fixed height for the panel itself. It also handles unusually
        // long error messages or a smaller external screen.
        ScrollView(.vertical) {
            WakeBarPanel(controller: controller, constrainedScale: fit.scale, onSizeChange: onIdealSizeChange)
                .frame(maxWidth: .infinity, alignment: .top)
        }
        // A fitting viewport cannot scroll naturally, so do not propagate
        // scrollDisabled down to the independently scrollable wake-event list.
        .scrollBounceBehavior(.basedOnSize)
        .scrollContentBackground(.hidden)
        .scrollIndicators(fit.needsScroll ? .visible : .hidden)
        .frame(width: fit.size.width, height: fit.size.height)
    }
}

@MainActor final class WakeAppDelegate: NSObject, NSApplicationDelegate {
    private let controller = WakeController()
    private let popover = NSPopover()
    private let viewport = WakePopoverViewport()
    private var statusItem: NSStatusItem?
    private var host: NSHostingController<WakePopoverRoot>?
    private var pollTask: Task<Void, Never>?
    private var stateSubscription: AnyCancellable?
    private var layoutSubscription: AnyCancellable?
    private var screenSubscription: AnyCancellable?
    private var statusSymbol: String?
    private var measurementQueued = false
    private var opening = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp])
            button.toolTip = "WakeBar"
            button.setAccessibilityLabel("WakeBar")
        }
        updateStatusIcon(controller.state)
        let content = WakePopoverRoot(controller: controller, viewport: viewport) { [weak self] _ in
            // Geometry is a notification, never an old frame to reuse.
            self?.scheduleMeasurement()
        }
        let hosting = NSHostingController(rootView: content)
        hosting.sizingOptions = []
        host = hosting
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = true
        stateSubscription = controller.$state.removeDuplicates().sink { [weak self] state in
            self?.updateStatusIcon(state)
        }
        layoutSubscription = controller.objectWillChange.sink { [weak self] in
            self?.scheduleMeasurement()
        }
        screenSubscription = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.scheduleMeasurement() }
        pollTask = Task { [weak self] in
            guard let self else { return }
            await controller.start()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { break }
                controller.tickClock()
                await controller.refresh()
            }
        }
    }

    private func updateStatusIcon(_ state: BackendState) {
        let active = state.lid.ac || state.lid.battery || state.idle.ac || state.idle.battery
        let name = active ? "moon.stars.fill" : "moon.stars"
        guard statusSymbol != name else { return }
        statusSymbol = name
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "WakeBar")
        image?.isTemplate = true
        statusItem?.button?.image = image
    }

    /// Coalesce preference changes, page switches, errors and event updates into
    /// one fresh ideal-size measurement after SwiftUI finishes the current turn.
    /// No outdated size captured by an earlier geometry callback is ever applied.
    private func scheduleMeasurement() {
        guard popover.isShown || opening, !measurementQueued else { return }
        measurementQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.measurementQueued = false
            guard self.popover.isShown || self.opening else { return }
            self.measureAndResize()
        }
    }

    private func measureAndResize() {
        let screen = statusItem?.button?.window?.screen ?? NSScreen.main
        let available = screen?.visibleFrame.size ?? CGSize(width: 1000, height: 768)
        let scale = WakePopoverSizing.effectiveScale(requested: controller.uiScale, availableWidth: available.width)
        let width = WakeLayout(scale: scale).panelWidth
        // Measure the current content, not the existing clipped viewport. A
        // detached sizing host has no window and no side effects on the open menu.
        let sizingHost = NSHostingController(rootView: WakeBarPanel(controller: controller, constrainedScale: scale))
        if let window = host?.view.window { sizingHost.view.appearance = window.effectiveAppearance }
        let ideal = sizingHost.sizeThatFits(in: CGSize(width: width, height: 10_000))
        guard ideal.width.isFinite, ideal.height.isFinite, ideal.width > 0, ideal.height > 0 else { return }
        let metrics = WakePopoverSizing.metrics(scale: scale, ideal: ideal, available: available)
        viewport.update(metrics)
        let size = metrics.size
        guard abs(popover.contentSize.width - size.width) > 0.5 || abs(popover.contentSize.height - size.height) > 0.5 else { return }
        let wasAnimating = popover.animates
        popover.animates = false
        popover.contentSize = size
        if popover.isShown, let button = statusItem?.button {
            // Keep the new size centered on the same status icon; AppKit handles
            // screen-edge constraints. Never close/reopen the popover on resize.
            popover.positioningRect = button.bounds
        }
        popover.animates = wasAnimating
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button, host != nil else { return }
        if popover.isShown { popover.performClose(sender); return }
        opening = true
        controller.resetWakePickerIfNeeded()
        measureAndResize()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        opening = false
        popover.contentViewController?.view.window?.makeKey()
        scheduleMeasurement()
        Task { await controller.refresh() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTask?.cancel()
        stateSubscription?.cancel()
        layoutSubscription?.cancel()
        screenSubscription?.cancel()
    }
}

@main struct WakeBarApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = WakeAppDelegate()
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}

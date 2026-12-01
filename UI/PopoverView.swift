import SwiftUI
import ServiceManagement

enum PopoverMotion {
    static let page: Animation = .easeInOut(duration: 0.22)
    static let state: Animation = .easeOut(duration: 0.20)
    static let segment: Animation = .spring(response: 0.26, dampingFraction: 0.84)
    static let hover: Animation = .easeOut(duration: 0.14)
}

private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

@MainActor
final class PopoverState: ObservableObject {
    @Published var settingsShown = false
    @Published var confirmingPasswordless = false
    @Published var hoveredDuration: SleepManager.Duration?
    @Published var hoveringSettings = false
    @Published var hoveringQuit = false
    @Published var hoveringConfigure = false
    @Published var dotPulsing = false

    func resetForDismissal() {
        settingsShown = false
        confirmingPasswordless = false
        hoveredDuration = nil
        hoveringSettings = false
        hoveringQuit = false
        hoveringConfigure = false
    }
}

struct PopoverView: View {
    static let width: CGFloat = 340

    @ObservedObject var manager: SleepManager
    @ObservedObject var state: PopoverState
    var quit: () -> Void
    var onHeightChange: (CGFloat) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Namespace private var timerNamespace

    private let accent = Color(red: 0.96, green: 0.68, blue: 0.26)

    private var active: Bool { manager.phase == .active }
    private var sleepSwitchOn: Bool { active || manager.phase == .stopping }
    private var transitioning: Bool { manager.phase == .starting || manager.phase == .stopping }

    private var pageAnimation: Animation? { reduceMotion ? nil : PopoverMotion.page }
    private var stateAnimation: Animation? { reduceMotion ? nil : PopoverMotion.state }
    private var segmentAnimation: Animation? { reduceMotion ? nil : PopoverMotion.segment }
    private var hoverAnimation: Animation? { reduceMotion ? nil : PopoverMotion.hover }

    private var status: String {
        if manager.configuring { return "Проверка разрешения…" }
        return switch manager.phase {
        case .off: "Обычный режим"
        case .starting: "Включение…"
        case .active: "Сон отключён"
        case .stopping: "Восстановление сна…"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            // Both pages participate in layout, so navigation never resizes the window.
            ZStack(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 14) {
                    modeCard
                    timerSection
                }
                .modifier(PageVisibility(visible: !state.settingsShown, offset: -8))

                settingsSection
                    .modifier(PageVisibility(visible: state.settingsShown, offset: 8))
            }
            .clipped()

            if !manager.passwordlessReady {
                passwordlessPrompt
            }
            if let message = manager.message {
                messageBanner(message)
            }
            Divider()
                .opacity(0.55)
            footer
        }
        .padding(16)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
            }
        )
        .onPreferenceChange(ContentHeightKey.self) { height in
            onHeightChange(height)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .tint(accent)
    }

    private struct PageVisibility: ViewModifier {
        let visible: Bool
        let offset: CGFloat
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        func body(content: Content) -> some View {
            content
                .opacity(visible ? 1 : 0)
                .offset(x: visible || reduceMotion ? 0 : offset)
                .disabled(!visible)
                .allowsHitTesting(visible)
                .accessibilityHidden(!visible)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 11)
                    .fill(LinearGradient(
                        colors: [Color(red: 0.24, green: 0.22, blue: 0.28), Color(red: 0.11, green: 0.10, blue: 0.14)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                    .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                Image(systemName: "eye.fill")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(accent)
            }
            .frame(width: 40, height: 40)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("Nocturne")
                    .font(.system(size: 18, weight: .semibold))
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 6, height: 6)
                        .opacity(transitioning && state.dotPulsing ? 0.35 : 1.0)
                        .onAppear { updateDotPulse(transitioning) }
                        .onChange(of: reduceMotion) { _, _ in updateDotPulse(transitioning) }
                        .onChange(of: transitioning) { _, isTransitioning in
                            updateDotPulse(isTransitioning)
                        }
                    Text(status)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .contentTransition(reduceMotion ? .identity : .opacity)
                }
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 3) {
                if let percent = manager.battery.percent {
                    HStack(spacing: 4) {
                        Image(systemName: batterySymbol(percent: percent))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        Text("\(percent)%")
                            .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                            .contentTransition(reduceMotion ? .identity : .numericText())
                    }
                    .animation(stateAnimation, value: percent)
                }
                Text(powerLabel)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .combine)
        }
        .frame(maxWidth: .infinity)
        .animation(stateAnimation, value: manager.phase)
    }

    private func updateDotPulse(_ isTransitioning: Bool) {
        guard isTransitioning, !reduceMotion else {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { state.dotPulsing = false }
            return
        }
        withAnimation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true)) {
            state.dotPulsing = true
        }
    }

    // MARK: - Main Toggle Card

    private var modeCard: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(active ? accent : .secondary)
                    .accessibilityHidden(true)
                Text("Закрытая крышка")
                    .font(.system(size: 14, weight: .semibold))
                Text(sleepSwitchOn ? "Mac продолжает работать" : "Отключить сон при закрытии")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .contentTransition(reduceMotion ? .identity : .opacity)
            }
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            Toggle("", isOn: Binding(get: { sleepSwitchOn }, set: { _ in manager.toggle() }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.regular)
                .disabled(transitioning || manager.configuring)
                .accessibilityLabel("Не засыпать при закрытой крышке")
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(
                colors: [accent.opacity(active ? 0.22 : 0.10), Color.primary.opacity(0.035)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 13)
        )
        .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(accent.opacity(active ? 0.38 : 0.19)) }
        .animation(stateAnimation, value: active)
    }

    // MARK: - Timer

    private var timerSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Таймер")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if active {
                    Text(timeLabel)
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(accent)
                        .contentTransition(reduceMotion ? .identity : .numericText(countsDown: true))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: timeLabel)
                        .transition(
                            reduceMotion
                                ? .identity
                                : .opacity.combined(with: .scale(scale: 0.94, anchor: .trailing))
                        )
                        .accessibilityLabel("Осталось \(timeLabel)")
                }
            }

            HStack(spacing: 3) {
                ForEach(SleepManager.Duration.allCases, id: \.self) { duration in
                    let selected = manager.duration == duration
                    let hovered = state.hoveredDuration == duration && !selected && !transitioning
                    Button {
                        withAnimation(segmentAnimation) {
                            manager.duration = duration
                        }
                    } label: {
                        Text(duration.label)
                            .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.primary : (hovered ? Color.primary.opacity(0.85) : Color.secondary))
                            .frame(maxWidth: .infinity)
                            .frame(height: 29)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                        .fill(active ? accent.opacity(0.22) : Color.primary.opacity(0.10))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                                .strokeBorder(active ? accent.opacity(0.4) : Color.primary.opacity(0.12), lineWidth: 1)
                                        )
                                        .matchedGeometryEffect(id: "selectedDuration", in: timerNamespace)
                                } else if hovered {
                                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                        .fill(Color.primary.opacity(0.055))
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(transitioning)
                    .onHover { isHovering in
                        withAnimation(hoverAnimation) {
                            state.hoveredDuration = isHovering ? duration : (state.hoveredDuration == duration ? nil : state.hoveredDuration)
                        }
                    }
                    .accessibilityLabel(duration.spokenLabel)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(3)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.primary.opacity(0.055))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
            )
        }
        .frame(maxWidth: .infinity)
        .animation(stateAnimation, value: active)
    }

    // MARK: - Passwordless Prompt

    private var passwordlessPrompt: some View {
        HStack(spacing: 8) {
            Image(systemName: "key.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(accent)
            Text("Первый запуск — с паролем")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                state.confirmingPasswordless = true
            } label: {
                Text(manager.configuring ? "Настройка…" : "Настроить")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        Color.primary.opacity(state.hoveringConfigure ? 0.16 : 0.10),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .disabled(manager.phase != .off || manager.configuring)
            .onHover { isHovering in
                withAnimation(hoverAnimation) { state.hoveringConfigure = isHovering }
            }
            .confirmationDialog(
                "Разрешить Nocturne управлять сном без пароля?",
                isPresented: $state.confirmingPasswordless,
                titleVisibility: .visible
            ) {
                Button("Продолжить") { manager.configurePasswordless() }
            } message: {
                Text("macOS один раз запросит пароль администратора для добавления правила sudoers.")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    // MARK: - Message Banner

    private func messageBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: manager.messageIsError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(manager.messageIsError ? Color.orange : Color.secondary)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(manager.messageIsError ? Color.orange : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .fill(manager.messageIsError ? Color.orange.opacity(0.11) : Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .strokeBorder(manager.messageIsError ? Color.orange.opacity(0.24) : Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    // MARK: - Settings

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Настройки")
                    .font(.system(size: 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if manager.passwordlessReady {
                    Label("Без пароля", systemImage: "checkmark.circle")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Работа без пароля настроена")
                }
            }

            VStack(spacing: 0) {
                HStack(spacing: 9) {
                    settingLabel("Запускать при входе", icon: "arrow.right.to.line")
                    Toggle("Запускать при входе", isOn: Binding(
                        get: { manager.loginStatus == .enabled || manager.loginStatus == .requiresApproval },
                        set: { manager.setOpenAtLogin($0) }
                    ))
                    .labelsHidden()
                    .controlSize(.small)
                }
                .padding(10)

                if manager.loginStatus == .requiresApproval {
                    Button("Разрешить в настройках macOS") {
                        SMAppService.openSystemSettingsLoginItems()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .bottom], 10)
                }

                Divider().padding(.horizontal, 10)

                HStack(spacing: 9) {
                    settingLabel("Сон при низком заряде", icon: "battery.25percent")
                    Toggle("Сон при низком заряде", isOn: $manager.batteryGuard)
                        .labelsHidden()
                        .controlSize(.small)
                }
                .padding(10)

                Divider().padding(.horizontal, 10)

                HStack(spacing: 8) {
                    Text("Порог заряда")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(manager.threshold)%")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .contentTransition(reduceMotion ? .identity : .numericText(value: Double(manager.threshold)))
                        .animation(stateAnimation, value: manager.threshold)
                        .accessibilityHidden(true)
                    Stepper("Порог заряда", value: $manager.threshold, in: 5...100, step: 5)
                        .labelsHidden()
                        .controlSize(.small)
                        .accessibilityValue("\(manager.threshold) %")
                }
                .padding(10)
                .disabled(!manager.batteryGuard)
                .opacity(manager.batteryGuard ? 1 : 0.6)
                .animation(stateAnimation, value: manager.batteryGuard)
            }
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)) }
            .toggleStyle(.switch)
        }
    }

    private func settingLabel(_ title: String, icon: String) -> some View {
        Label {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
        } icon: {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Button {
                withAnimation(pageAnimation) {
                    state.settingsShown.toggle()
                }
            } label: {
                Label(
                    state.settingsShown ? "Назад" : "Настройки",
                    systemImage: state.settingsShown ? "chevron.left" : "slider.horizontal.3"
                )
                .contentTransition(reduceMotion ? .identity : .opacity)
                .frame(minWidth: 96, alignment: .leading)
                .padding(.horizontal, 8)
                .frame(height: 27)
                .background(
                    Color.primary.opacity(state.hoveringSettings ? 0.10 : 0.045),
                    in: RoundedRectangle(cornerRadius: 7)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovering in
                withAnimation(hoverAnimation) { state.hoveringSettings = isHovering }
            }

            Spacer()

            Button(action: quit) {
                Text("Выйти")
                    .foregroundStyle(state.hoveringQuit ? Color.primary : Color.secondary)
                    .padding(.horizontal, 8)
                    .frame(height: 27)
                    .background(
                        Color.primary.opacity(state.hoveringQuit ? 0.08 : 0),
                        in: RoundedRectangle(cornerRadius: 7)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovering in
                withAnimation(hoverAnimation) { state.hoveringQuit = isHovering }
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        .font(.system(size: 12, weight: .medium))
        .frame(maxWidth: .infinity)
    }

    // MARK: - Helpers

    private var statusDotColor: Color {
        switch manager.phase {
        case .active: accent
        case .starting, .stopping: accent.opacity(0.55)
        case .off: Color.secondary.opacity(0.45)
        }
    }

    private func batterySymbol(percent: Int) -> String {
        if manager.battery.power == .ac { return "bolt.fill" }
        switch percent {
        case 85...100: return "battery.100percent"
        case 60..<85: return "battery.75percent"
        case 35..<60: return "battery.50percent"
        case 15..<35: return "battery.25percent"
        default: return "battery.0percent"
        }
    }

    private var powerLabel: String {
        switch manager.battery.power {
        case .ac: "От сети"
        case .battery: "От батареи"
        case .unknown: "Питание неизвестно"
        }
    }

    private var timeLabel: String {
        guard let remaining = manager.remaining else { return "Бессрочно" }
        let seconds = Int(remaining.rounded(.up))
        return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
}

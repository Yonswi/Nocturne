import AppKit
import Combine
import SwiftUI

@main
@MainActor
enum NocturneApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
        withExtendedLifetime(delegate) {}
    }
}

@MainActor
private final class PopoverHostingController: NSViewController {
    private let hostingView: NSHostingView<PopoverView>

    init(rootView: PopoverView) {
        self.hostingView = NSHostingView(rootView: rootView)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.masksToBounds = true

        hostingView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: container.topAnchor),
            hostingView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hostingView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        self.view = container
    }

    var measuredHeight: CGFloat {
        hostingView.layoutSubtreeIfNeeded()
        return ceil(hostingView.fittingSize.height)
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let manager = SleepManager()
    private let popoverState = PopoverState()
    private let popover = NSPopover()
    private var popoverController: PopoverHostingController?
    private var lastMeasuredHeight: CGFloat = 0
    private var item: NSStatusItem?
    private var status: AnyCancellable?
    private var globalClickMonitor: Any?
    private var statusWindowMoveObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        let controller = PopoverHostingController(rootView: PopoverView(
            manager: manager,
            state: popoverState,
            quit: { NSApp.terminate(nil) },
            onHeightChange: { [weak self] height in
                self?.updatePopoverHeight(height)
            }
        ))
        self.popoverController = controller
        popover.contentViewController = controller
        status = manager.$phase.sink { [weak self] phase in self?.updateStatus(phase) }

        let spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.closePopover() }
        }
        let screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.closePopover() }
        }
        workspaceObservers = [spaceObserver, screenObserver]
    }

    func applicationDidResignActive(_ notification: Notification) {
        closePopover()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        stopPopoverMonitors()
        return manager.prepareToQuit { sender.reply(toApplicationShouldTerminate: $0) }
    }

    func popoverWillShow(_ notification: Notification) {
        popover.contentViewController?.view.window?.animationBehavior = .none
    }

    func popoverDidShow(_ notification: Notification) {
        manager.setPanelVisible(true)
        startPopoverMonitors()
    }

    func popoverDidClose(_ notification: Notification) {
        manager.setPanelVisible(false)
        stopPopoverMonitors()
        popoverState.resetForDismissal()
    }

    private func closePopover() {
        guard popover.isShown else { return }
        popover.animates = false
        popover.contentViewController?.view.window?.animationBehavior = .none
        popover.performClose(nil)
    }

    private func startPopoverMonitors() {
        if globalClickMonitor == nil {
            globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] _ in
                Task { @MainActor in self?.closePopover() }
            }
        }
        if statusWindowMoveObserver == nil, let statusWindow = item?.button?.window {
            statusWindowMoveObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didMoveNotification,
                object: statusWindow,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.repositionPopover() }
            }
        }
    }

    private func stopPopoverMonitors() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
        if let observer = statusWindowMoveObserver {
            NotificationCenter.default.removeObserver(observer)
            statusWindowMoveObserver = nil
        }
    }

    private func repositionPopover() {
        guard popover.isShown, let button = item?.button else { return }
        popover.animates = false
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    @objc private func togglePopover() {
        if popover.isShown {
            closePopover()
        } else if let button = item?.button {
            manager.refresh()
            if popoverState.settingsShown {
                popoverState.resetForDismissal()
            }
            popover.animates = false
            let measured = popoverController?.measuredHeight ?? lastMeasuredHeight
            if measured > 1 {
                lastMeasuredHeight = measured
                popover.contentSize = NSSize(width: PopoverView.width, height: measured)
            }
            NSApp.activate()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.animationBehavior = .none
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func updatePopoverHeight(_ rawHeight: CGFloat) {
        let height = ceil(rawHeight)
        guard height > 1 else { return }
        lastMeasuredHeight = height
        let target = NSSize(width: PopoverView.width, height: height)
        guard abs(popover.contentSize.height - target.height) > 0.5
            || abs(popover.contentSize.width - target.width) > 0.5
        else { return }

        popover.animates = false
        popover.contentSize = target
    }

    private func updateStatus(_ phase: SleepManager.Phase) {
        let active = phase == .active || phase == .stopping
        let image = NSImage(systemSymbolName: active ? "eye.fill" : "eye.slash",
                            accessibilityDescription: nil)
        image?.isTemplate = true
        item?.button?.image = image
        let description: String = switch phase {
            case .off: "Обычный режим"
            case .starting: "Включение"
            case .active: "Сон отключён"
            case .stopping: "Восстановление сна"
        }
        item?.button?.toolTip = "Nocturne · \(description)"
        item?.button?.setAccessibilityLabel("Nocturne, \(description)")
    }
}

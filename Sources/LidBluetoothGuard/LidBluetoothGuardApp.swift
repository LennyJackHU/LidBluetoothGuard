import AppKit
import Darwin
import Foundation
import IOKit
import SwiftUI

private final class BluetoothPowerController {
    private static let off: Int32 = 0
    private static let on: Int32 = 1
    private typealias GetPowerState = @convention(c) () -> Int32
    private typealias SetPowerState = @convention(c) (Int32) -> Void

    private let handle: UnsafeMutableRawPointer?
    private let getPowerState: GetPowerState?
    private let setPowerState: SetPowerState?

    init() {
        let frameworkPath = "/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth"
        handle = dlopen(frameworkPath, RTLD_NOW | RTLD_LOCAL)

        if let handle {
            getPowerState = dlsym(handle, "IOBluetoothPreferenceGetControllerPowerState").map {
                unsafeBitCast($0, to: GetPowerState.self)
            }
            setPowerState = dlsym(handle, "IOBluetoothPreferenceSetControllerPowerState").map {
                unsafeBitCast($0, to: SetPowerState.self)
            }
        } else {
            getPowerState = nil
            setPowerState = nil
        }
    }

    deinit {
        if let handle {
            dlclose(handle)
        }
    }

    func read() -> Bool? {
        guard let getPowerState, setPowerState != nil else { return nil }
        switch getPowerState() {
        case Self.on: return true
        case Self.off: return false
        default: return nil
        }
    }

    func write(_ on: Bool) {
        setPowerState?(on ? Self.on : Self.off)
    }
}

private final class ClamshellMonitor {
    private static let clamshellStateChangeMessage: UInt32 = {
        let systemIOKit = UInt32(0x38) << 26
        let subsystemPowerManagement = UInt32(13) << 14
        return systemIOKit | subsystemPowerManagement | UInt32(0x100)
    }()

    private var rootDomain: io_service_t = 0
    private var notificationPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private let onChange: (LidState) -> Void

    init(onChange: @escaping (LidState) -> Void) {
        self.onChange = onChange
        start()
    }

    deinit {
        if notifier != 0 {
            IOObjectRelease(notifier)
        }

        if rootDomain != 0 {
            IOObjectRelease(rootDomain)
        }

        if let notificationPort {
            IONotificationPortDestroy(notificationPort)
        }
    }

    private func start() {
        rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard rootDomain != 0 else {
            onChange(.unavailable)
            return
        }

        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            onChange(Self.readState(rootDomain: rootDomain))
            return
        }

        notificationPort = port
        if let runLoopSource = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }

        let refCon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        let result = IOServiceAddInterestNotification(
            port,
            rootDomain,
            kIOGeneralInterest,
            { refCon, _, messageType, _ in
                guard messageType == ClamshellMonitor.clamshellStateChangeMessage, let refCon else {
                    return
                }

                let monitor = Unmanaged<ClamshellMonitor>.fromOpaque(refCon).takeUnretainedValue()
                let state = ClamshellMonitor.readState(rootDomain: monitor.rootDomain)

                if Thread.isMainThread {
                    monitor.onChange(state)
                } else {
                    DispatchQueue.main.async {
                        monitor.onChange(state)
                    }
                }
            },
            refCon,
            &notifier
        )

        if result != KERN_SUCCESS {
            onChange(Self.readState(rootDomain: rootDomain))
            return
        }

        onChange(Self.readState(rootDomain: rootDomain))
    }

    var currentState: LidState {
        rootDomain == 0 ? .unavailable : Self.readState(rootDomain: rootDomain)
    }

    private static func readState(rootDomain: io_service_t) -> LidState {
        guard let property = IORegistryEntryCreateCFProperty(
            rootDomain,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        ) else {
            return .unavailable
        }

        let value = property.takeRetainedValue()
        if CFGetTypeID(value) == CFBooleanGetTypeID() {
            return CFBooleanGetValue((value as! CFBoolean)) ? .closed : .open
        }

        if let number = value as? NSNumber {
            return number.boolValue ? .closed : .open
        }

        return .unavailable
    }
}

private final class AppModel: ObservableObject {
    @Published var guardEnabled: Bool {
        didSet {
            defaults.set(guardEnabled, forKey: "guardEnabled")
            policy.reset()
            if guardEnabled { reconcile() }
        }
    }

    @Published var restoreOnOpen: Bool {
        didSet {
            defaults.set(restoreOnOpen, forKey: "restoreOnOpen")
            policy.restoreOnOpen = restoreOnOpen
        }
    }

    private let defaults = UserDefaults.standard
    private let policy: LidPolicy
    private var monitor: ClamshellMonitor?
    private var wakeObserver: NSObjectProtocol?

    init() {
        let enabled = defaults.object(forKey: "guardEnabled") as? Bool ?? true
        let restore = defaults.bool(forKey: "restoreOnOpen")
        guardEnabled = enabled
        restoreOnOpen = restore
        let bluetooth = BluetoothPowerController()
        let key = "restorePendingV2"
        policy = LidPolicy(restoreOnOpen: restore,
                           read: bluetooth.read, write: bluetooth.write,
                           pending: enabled && defaults.bool(forKey: key),
                           save: { [defaults] in defaults.set($0, forKey: key) })
        monitor = ClamshellMonitor { [weak self] state in
            guard let self, self.guardEnabled else { return }
            self.policy.handle(state)
        }
        policy.currentLid = { [weak self] in self?.monitor?.currentState ?? .unavailable }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.guardEnabled else { return }
            self.policy.woke()
        }
    }

    deinit {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    private func reconcile() {
        guard guardEnabled, let monitor else { return }
        policy.handle(monitor.currentState)
    }

    var menuBarImage: String {
        guardEnabled ? "power.circle" : "pause.circle"
    }
}

@main
struct LidBluetoothGuardApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            Toggle("合盖时关闭蓝牙", isOn: $model.guardEnabled)
            Toggle("开盖后恢复蓝牙", isOn: $model.restoreOnOpen)
                .disabled(!model.guardEnabled)

            Divider()

            Button("退出") {
                NSApplication.shared.terminate(nil)
            }
        } label: {
            Image(systemName: model.menuBarImage)
        }
    }
}

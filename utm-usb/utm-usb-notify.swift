// utm-usb-notify: event-driven (no polling) USB hotplug watcher.
// Posts a desktop notification for each newly attached USB device with a
// "Pass to UTM" action that runs `utmctl usb connect <vm> <vid:pid>`.
//
// Must run from inside an .app bundle (UNUserNotificationCenter requirement);
// see utm-usb-service for the build/install step.

import Foundation
import IOKit
import IOKit.usb
import UserNotifications

let utmctl = ProcessInfo.processInfo.environment["UTMCTL"]
    ?? "/Applications/UTM.app/Contents/MacOS/utmctl"
let vmName = ProcessInfo.processInfo.environment["UTM_VM_NAME"] ?? "Ubuntu 26.04"

let categoryID = "USB_DEVICE"
let actionPass = "PASS"
let actionIgnore = "IGNORE"

func log(_ s: String) {
    FileHandle.standardError.write(Data("[\(Date())] \(s)\n".utf8))
}

func prop(_ entry: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue()
}

// MARK: - Passthrough

func passThrough(vidpid: String, name: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: utmctl)
    p.arguments = ["usb", "connect", vmName, vidpid]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    p.terminationHandler = { proc in
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(),
                          encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        log("utmctl exit \(proc.terminationStatus): \(text)")
        if proc.terminationStatus != 0 { logDiagnostics() }
        let ok = proc.terminationStatus == 0
        post(title: ok ? "Connected to \(vmName)" : "UTM passthrough failed",
             body: ok ? "\(name) (\(vidpid))" : (text.isEmpty ? "\(name) (\(vidpid))" : text),
             vidpid: nil, name: name)
    }
    do { try p.run() } catch { log("failed to run utmctl: \(error)") }
}

/// On failure, record what utmctl can see from this (launchd) context.
func logDiagnostics() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: utmctl)
    p.arguments = ["list"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    do { try p.run() } catch { log("diag: \(error)"); return }
    let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    p.waitUntilExit()
    log("diag: utmctl list (exit \(p.terminationStatus)): \(text.debugDescription)")
    log("diag: vm name bytes: \(Array(vmName.utf8))")
    log("diag: env: \(ProcessInfo.processInfo.environment)")
}

// MARK: - Notifications

final class Delegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ c: UNUserNotificationCenter,
                                willPresent n: UNNotification,
                                withCompletionHandler h: @escaping (UNNotificationPresentationOptions) -> Void) {
        h([.banner, .list, .sound])
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter,
                                didReceive r: UNNotificationResponse,
                                withCompletionHandler h: @escaping () -> Void) {
        let info = r.notification.request.content.userInfo
        if let vidpid = info["vidpid"] as? String {
            let name = info["name"] as? String ?? vidpid
            // Clicking the banner body counts as accepting, as does the action button.
            if r.actionIdentifier == actionPass || r.actionIdentifier == UNNotificationDefaultActionIdentifier {
                passThrough(vidpid: vidpid, name: name)
            }
        }
        h()
    }
}

func post(title: String, body: String, vidpid: String?, name: String) {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    if let vidpid {
        content.categoryIdentifier = categoryID
        content.userInfo = ["vidpid": vidpid, "name": name]
        content.sound = .default
        content.interruptionLevel = .timeSensitive
    }
    let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(req) { if let e = $0 { log("notify error: \(e)") } }
}

// MARK: - IOKit hotplug (callback-driven, no polling)

func handleDevices(_ iterator: io_iterator_t, announce: Bool) {
    while case let dev = IOIteratorNext(iterator), dev != 0 {
        defer { IOObjectRelease(dev) }
        guard announce,
              let vid = prop(dev, "idVendor") as? Int,
              let pid = prop(dev, "idProduct") as? Int else { continue }
        let product = prop(dev, "USB Product Name") as? String
        let vendor = prop(dev, "USB Vendor Name") as? String
        let name = product ?? vendor ?? "Unknown USB device"
        let vidpid = String(format: "%04X:%04X", vid, pid)
        log("attached: \(name) \(vidpid)")
        post(title: "USB device connected: \(name)",
             body: "\(vidpid)\(vendor.map { " — \($0)" } ?? "")\nPass through to \(vmName)?",
             vidpid: vidpid, name: name)
    }
}

func startWatching() {
    guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
        log("IONotificationPortCreate failed"); exit(1)
    }
    CFRunLoopAddSource(CFRunLoopGetMain(),
                       IONotificationPortGetRunLoopSource(port).takeUnretainedValue(),
                       .defaultMode)

    var iter: io_iterator_t = 0
    let kr = IOServiceAddMatchingNotification(
        port, kIOFirstMatchNotification, IOServiceMatching("IOUSBHostDevice"),
        { _, it in handleDevices(it, announce: true) }, nil, &iter)
    guard kr == KERN_SUCCESS else { log("IOServiceAddMatchingNotification: \(kr)"); exit(1) }
    // Arm the notification and swallow devices that were already present.
    handleDevices(iter, announce: false)
    log("watching for USB devices (vm: \(vmName))")
}

// MARK: - main

let center = UNUserNotificationCenter.current()
let delegate = Delegate()
center.delegate = delegate
center.setNotificationCategories([
    UNNotificationCategory(
        identifier: categoryID,
        actions: [
            UNNotificationAction(identifier: actionPass, title: "Pass to \(vmName)", options: []),
            UNNotificationAction(identifier: actionIgnore, title: "Ignore", options: []),
        ],
        intentIdentifiers: [], options: [])
])
center.requestAuthorization(options: [.alert, .sound]) { granted, err in
    if !granted { log("notification permission not granted: \(String(describing: err))") }
}
startWatching()
RunLoop.main.run()

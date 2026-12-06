import Foundation

// Called from the Native tab's "Ask Swift" button through zigui.napi.swift; answers on a
// background task, the way real platform work (StoreKit, sign-in) answers.
@objc(ExampleSwift) final class ExampleSwift: NSObject {
    @objc static func hello(_ name: String) {
        Task.detached {
            let os = ProcessInfo.processInfo.operatingSystemVersionString
            ZiguiBridge.post("example", "Hello, \(name), from Swift, \(os)")
        }
    }
}

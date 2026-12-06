import ZiguiBridgeC

// The app's Swift answers its Zig through here: zigui.napi.swift.take(channel) reads each body
// on a later frame. Safe from any thread or task.
public enum ZiguiBridge {
    public static func post(_ channel: String, _ body: String) {
        var c = channel
        var b = body
        c.withUTF8 { cb in
            b.withUTF8 { bb in
                zigui_bridge_post(cb.baseAddress, cb.count, bb.baseAddress, bb.count)
            }
        }
    }
}

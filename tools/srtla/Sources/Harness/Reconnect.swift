import Foundation

func runReconnect(port: UInt16) {
    let queue = DispatchQueue(label: "Harness.reconnect")
    let reconnector = SrtlaReconnector(queue: queue)
    reconnector.onReconnect = {
        FileHandle.standardOutput.write(Data("reconnect\n".utf8))
    }
    queue.sync { reconnector.start() }
    defer { queue.sync { reconnector.stop() } }
    while let command = readLine() {
        queue.sync {
            switch command {
            case "stop":
                reconnector.stop()
                FileHandle.standardOutput.write(Data("stopped\n".utf8))
            case "start":
                reconnector.start()
                FileHandle.standardOutput.write(Data("started\n".utf8))
            case "connected":
                reconnector.connected()
            case "disconnected":
                let prober = SrtlaPathProber(host: "127.0.0.1", port: port)
                if !reconnector.disconnected(prober: prober) {
                    exit(2)
                }
            default:
                exit(2)
            }
        }
    }
}

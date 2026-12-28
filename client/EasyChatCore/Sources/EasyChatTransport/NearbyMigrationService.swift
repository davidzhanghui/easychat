import Foundation
import Network

public struct NearbyPeer: Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// 基于 Bonjour (`_easychat-mig._tcp`) 的局域网近场换机设备发现服务。
public final class NearbyMigrationService: @unchecked Sendable {
    public static let serviceType = "_easychat-mig._tcp"

    private var listener: NWListener?
    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "com.easychat.nearby")

    public init() {}

    public func startAdvertising(deviceName: String, onState: @escaping @Sendable (String) -> Void) {
        stopAdvertising()
        do {
            let params = NWParameters.tcp
            let listener = try NWListener(using: params)
            listener.service = NWListener.Service(name: deviceName, type: Self.serviceType)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: onState("已开启近场广播")
                case .failed(let err): onState("广播异常: \(err.localizedDescription)")
                default: break
                }
            }
            listener.newConnectionHandler = { conn in
                conn.cancel()
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            onState("启动广播失败: \(error.localizedDescription)")
        }
    }

    public func stopAdvertising() {
        listener?.cancel()
        listener = nil
    }

    public func startBrowsing(onPeers: @escaping @Sendable ([NearbyPeer]) -> Void) {
        stopBrowsing()
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { results, _ in
            let peers: [NearbyPeer] = results.compactMap { result in
                if case .service(let name, _, _, _) = result.endpoint {
                    return NearbyPeer(id: name, name: name)
                }
                return nil
            }
            onPeers(peers)
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    public func stopBrowsing() {
        browser?.cancel()
        browser = nil
    }

    deinit {
        stopAdvertising()
        stopBrowsing()
    }
}

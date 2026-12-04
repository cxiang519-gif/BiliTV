//
//  BiliTV — Mac 上的大屏 Bilibili 客户端
//  Copyright (C) 2026 BiliTV contributors
//  SPDX-License-Identifier: GPL-3.0-only
//

import Foundation
import Compression
import Network
import BiliKit

/// One live danmaku as parsed off the wire.
struct LiveDanmakuEvent {
    let text: String
    let color: UInt32
    let fontSize: Int
    let mode: Danmaku.Mode
}

/// Bilibili live danmaku over websocket (hosts from
/// API.danmuInfo). Frames carry a 16-byte big-endian header;
/// op 7 = auth, op 2 = heartbeat, op 8 = auth ack, op 5 =
/// message. Message bodies may be zlib- or brotli-compressed
/// bundles of further frames. Only DANMU_MSG is surfaced.
final class LiveDanmakuClient {
    // Transport: Network.framework websocket. The comet
    // servers only accept the upgrade over HTTP/1.1 (their
    // HTTP/2 front answers "ResponseWriter is not a
    // http.Hijacker" and the connection dies), URLSession's
    // websocket task offers no way to force 1.1 and died
    // instantly with ENOTCONN on every host, while a plain
    // HTTP/1.1 upgrade gets 101 from the same host.
    // NWConnection's websocket speaks 1.1 by construction.
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "bilitv.livedanmaku")
    private var heartbeat: Task<Void, Never>?
    private var stopped = true
    private var retries = 0
    private var lastMsgAt = Date()
    private var currentRoom = 0
    private var gapWatchdog: Task<Void, Never>?
    var onEvent: ((LiveDanmakuEvent) -> Void)?

    func start(roomID: Int) {
        stopped = false
        retries = 0
        currentRoom = roomID
        lastMsgAt = Date()
        startGapWatchdog()
        connect(roomID: roomID)
    }

    /// Names any stretch of more than ten seconds with
    /// no danmaku while the socket is up, so "the stream
    /// pauses, then resumes" can be told apart from a
    /// rendering stall with data in hand.
    private func startGapWatchdog() {
        gapWatchdog?.cancel()
        gapWatchdog = Task { [weak self] in
            var logged = false
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, !self.stopped else { return }
                let idle = Date().timeIntervalSince(self.lastMsgAt)
                if idle > 10, !logged {
                    blog("live danmaku gap: no messages for \(Int(idle))s room=\(self.currentRoom)")
                    logged = true
                } else if idle <= 10 {
                    logged = false
                }
            }
        }
    }

    func stop() {
        stopped = true
        gapWatchdog?.cancel()
        heartbeat?.cancel()
        connection?.cancel()
        connection = nil
    }

    private func connect(roomID: Int) {
        Task { [weak self] in
            guard let self, !self.stopped else { return }
            do {
                let info = try await API.danmuInfo(roomID: roomID)
                guard !self.stopped else { return }
                self.open(roomID: roomID,
                          host: info.hosts.first ?? "broadcastlv.chat.bilibili.com:443",
                          token: info.token)
            } catch {
                blog("live danmaku info failed room=\(roomID): \(error)")
                self.scheduleReconnect(roomID: roomID)
            }
        }
    }

    private func open(roomID: Int, host: String, token: String) {
        connection?.cancel()
        // host arrives as "name:port"; the comet server aborts
        // upgrades addressed to "/", so the endpoint must
        // carry the /sub path — only the URL form supplies it.
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        let params = NWParameters(tls: NWProtocolTLS.Options(), tcp: NWProtocolTCP.Options())
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        guard let url = URL(string: "wss://\(host)/sub") else { return }
        let conn = NWConnection(to: .url(url), using: params)
        connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                blog("live danmaku ws open room=\(roomID) host=\(host)")
                let uid = BiliClient.shared.currentAccount?.mid ?? 0
                var auth: [String: Any] = ["uid": uid, "roomid": roomID, "protover": 3,
                                           "platform": "web", "type": 2, "key": token]
                let buvid = BiliClient.shared.currentBuvid
                if !buvid.isEmpty { auth["buvid"] = buvid }
                if let body = try? JSONSerialization.data(withJSONObject: auth) {
                    self.send(self.frame(op: 7, body: body))
                }
                self.receiveNext(roomID: roomID)
            case .failed(let error):
                if !self.stopped {
                    blog("live danmaku ws closed: \(error)")
                    self.scheduleReconnect(roomID: roomID)
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func send(_ data: Data) {
        guard let conn = connection else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "bili-frame", metadata: [metadata])
        conn.send(content: data, contentContext: context, isComplete: true,
                  completion: .idempotent)
    }

    private func receiveNext(roomID: Int) {
        guard let conn = connection, !stopped else { return }
        conn.receiveMessage { [weak self] content, _, _, error in
            guard let self else { return }
            if let content, !content.isEmpty {
                if content.count > 200_000 {
                    blog("live danmaku big frame \(content.count)B room=\(roomID)")
                }
                self.retries = 0
                self.handlePacket([UInt8](content), roomID: roomID)
                self.receiveNext(roomID: roomID)
            } else if let error {
                if !self.stopped {
                    blog("live danmaku ws closed: \(error)")
                    self.scheduleReconnect(roomID: roomID)
                }
            } else if !self.stopped {
                self.receiveNext(roomID: roomID)
            }
        }
    }

    private func frame(op: UInt32, body: Data) -> Data {
        var out = Data()
        var packetLen = UInt32(16 + body.count).bigEndian
        var headerLen = UInt16(16).bigEndian
        var ver = UInt16(1).bigEndian
        var opBE = op.bigEndian
        var seq = UInt32(1).bigEndian
        out.append(Data(bytes: &packetLen, count: 4))
        out.append(Data(bytes: &headerLen, count: 2))
        out.append(Data(bytes: &ver, count: 2))
        out.append(Data(bytes: &opBE, count: 4))
        out.append(Data(bytes: &seq, count: 4))
        out.append(body)
        return out
    }

    private func handlePacket(_ data: [UInt8], roomID: Int) {
        var offset = 0
        while offset + 16 <= data.count {
            let packetLen = Int(u32(data, offset))
            let headerLen = Int(u16(data, offset + 4))
            let ver = u16(data, offset + 6)
            let op = u32(data, offset + 8)
            if op != 5 { blog("live danmaku packet op=\(op) ver=\(ver) len=\(packetLen)") }
            guard packetLen >= 16, headerLen >= 16, offset + packetLen <= data.count else { return }
            let body = Array(data[(offset + headerLen)..<(offset + packetLen)])
            switch op {
            case 8:
                startHeartbeat()
            case 5:
                switch ver {
                case 2:
                    if let plain = inflate(body, brotli: false) { handlePacket(plain, roomID: roomID) }
                case 3:
                    if let plain = inflate(body, brotli: true) { handlePacket(plain, roomID: roomID) }
                default:
                    parseMessage(body)
                }
            default:
                break
            }
            offset += packetLen
        }
    }

    private func u16(_ d: [UInt8], _ o: Int) -> UInt16 {
        UInt16(d[o]) << 8 | UInt16(d[o + 1])
    }

    private func u32(_ d: [UInt8], _ o: Int) -> UInt32 {
        UInt32(d[o]) << 24 | UInt32(d[o + 1]) << 16 | UInt32(d[o + 2]) << 8 | UInt32(d[o + 3])
    }

    private func parseMessage(_ body: [UInt8]) {
        lastMsgAt = Date()
        guard let obj = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any],
              let cmd = obj["cmd"] as? String, cmd.hasPrefix("DANMU_MSG"),
              let info = obj["info"] as? [Any], info.count > 2,
              let meta = info[0] as? [Any], meta.count > 3,
              let text = info[1] as? String else { return }
        let modeCode = (meta[1] as? NSNumber)?.intValue ?? 1
        let fontSize = (meta[2] as? NSNumber)?.intValue ?? 25
        let color = (meta[3] as? NSNumber)?.uint32Value ?? 0xFFFFFF
        let mode: Danmaku.Mode = modeCode == 5 ? .top : (modeCode == 4 ? .bottom : .scroll)
        onEvent?(LiveDanmakuEvent(text: text, color: color, fontSize: fontSize, mode: mode))
    }

    private func inflate(_ body: [UInt8], brotli: Bool) -> [UInt8]? {
        var input = body
        if !brotli, input.count > 2 { input = Array(input.dropFirst(2)) } // zlib wrapper header
        guard !input.isEmpty else { return nil }
        let algorithm = brotli ? COMPRESSION_BROTLI : COMPRESSION_ZLIB
        // The stream struct's fields are non-optional pointers in
        // this SDK, so zero it through a raw allocation instead
        // of a memberwise init.
        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        memset(streamPtr, 0, MemoryLayout<compression_stream>.size)
        guard compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK else {
            streamPtr.deallocate()
            return nil
        }
        defer {
            compression_stream_destroy(streamPtr)
            streamPtr.deallocate()
        }
        var output: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 65536)
        input.withUnsafeBufferPointer { srcPtr in
            streamPtr.pointee.src_ptr = srcPtr.baseAddress!
            streamPtr.pointee.src_size = srcPtr.count
            while true {
                var status = COMPRESSION_STATUS_ERROR
                chunk.withUnsafeMutableBufferPointer { dstPtr in
                    streamPtr.pointee.dst_ptr = dstPtr.baseAddress!
                    streamPtr.pointee.dst_size = dstPtr.count
                    status = compression_stream_process(streamPtr, 0)
                }
                let produced = chunk.count - streamPtr.pointee.dst_size
                if produced > 0 { output.append(contentsOf: chunk[..<produced]) }
                if status == COMPRESSION_STATUS_END { break }
                if status != COMPRESSION_STATUS_OK { break }
                if streamPtr.pointee.src_size == 0, produced == 0 { break }
            }
        }
        return output.isEmpty ? nil : output
    }

    private func startHeartbeat() {
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self, !self.stopped, self.connection != nil else { return }
                self.send(self.frame(op: 2, body: Data()))
            }
        }
    }

    private func scheduleReconnect(roomID: Int) {
        guard !stopped, retries < 20 else { return }
        retries += 1
        heartbeat?.cancel()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !self.stopped else { return }
            self.connect(roomID: roomID)
        }
    }
}

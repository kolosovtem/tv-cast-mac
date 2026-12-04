// На телевизор
// Отправка видео, фото, музыки и ссылок с Mac на телевизор без Apple TV: DLNA и Chromecast.
// Разработано produmano.kg - реклама: Агентство Добрых Дел (dobroe.agency)
// Лицензия MIT. https://github.com/kolosovtem/tv-cast-mac

import AppKit
import SwiftUI
import Network
import Security
import ImageIO
import Combine
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Константы

var kAppName: String { T("На телевизор", "Cast to TV") }

// MARK: - Язык интерфейса (RU / EN)
// «auto» - по языку системы: русский для ru/uk/be/kk/ky/uz, иначе английский.

enum Lang {
    static let key = "language"
    static var setting: String { UserDefaults.standard.string(forKey: key) ?? "auto" }
    static var isRU: Bool {
        switch setting {
        case "ru": return true
        case "en": return false
        default:
            let code = String((Locale.preferredLanguages.first ?? "en").prefix(2)).lowercased()
            return ["ru", "uk", "be", "kk", "ky", "uz", "tg", "hy", "az"].contains(code)
        }
    }
}

func T(_ ru: String, _ en: String) -> String { Lang.isRU ? ru : en }
let kAdURL     = URL(string: "https://dobroe.agency/")!
let kThanksURL = URL(string: "https://t.me/dobroeagency")!
let kDevURL    = URL(string: "https://produmano.kg/")!
let kRepoURL   = URL(string: "https://github.com/kolosovtem/tv-cast-mac")!

// MARK: - Типы

enum MediaKind { case video, audio, image }

enum PlayState { case idle, loading, playing, paused, stopped, error }

struct MediaItem {
    let title: String
    let kind: MediaKind
    var mime: String
    let file: URL?
    let remote: URL?
}

struct TVDevice: Identifiable, Equatable {
    enum Kind { case dlna, cast }
    let id: String
    var name: String
    var subtitle: String
    let kind: Kind
    var host: String = ""
    var avTransportURL: URL? = nil
    var avTransportType = "urn:schemas-upnp-org:service:AVTransport:1"
    var renderingURL: URL? = nil
    var renderingType = "urn:schemas-upnp-org:service:RenderingControl:1"
    var dialURL: URL? = nil
    var castEndpoint: NWEndpoint? = nil
}

struct RendererStatus {
    var state: PlayState? = nil
    var position: Double? = nil
    var duration: Double? = nil
    var volume: Double? = nil
    var finished = false
    var error: String? = nil
}

protocol Renderer: AnyObject {
    var onStatus: ((RendererStatus) -> Void)? { get set }
    func localAddress(_ done: @escaping (String?) -> Void)
    func load(_ item: MediaItem, url: URL)
    func play()
    func pause()
    func stop()
    func seek(_ seconds: Double)
    func setVolume(_ v: Double)
    func poll()
    func close()
}

// MARK: - Вспомогательное

func xmlEscape(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;")
     .replacingOccurrences(of: "<", with: "&lt;")
     .replacingOccurrences(of: ">", with: "&gt;")
     .replacingOccurrences(of: "\"", with: "&quot;")
     .replacingOccurrences(of: "'", with: "&apos;")
}

func tagValue(_ name: String, _ xml: String) -> String? {
    let pattern = "<(?:[A-Za-z0-9_]+:)?\(name)(?:\\s[^>]*)?>([\\s\\S]*?)</(?:[A-Za-z0-9_]+:)?\(name)>"
    guard let re = try? NSRegularExpression(pattern: pattern),
          let m = re.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
          let r = Range(m.range(at: 1), in: xml) else { return nil }
    return String(xml[r]).trimmingCharacters(in: .whitespacesAndNewlines)
}

func hms(_ s: Double) -> String {
    let t = max(0, Int(s.rounded()))
    return String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
}

func parseHMS(_ s: String?) -> Double? {
    guard let s, !s.isEmpty, s != "NOT_IMPLEMENTED" else { return nil }
    let parts = s.split(separator: ":").map { Double($0) }
    guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
    return parts.reduce(0.0) { $0 * 60 + ($1 ?? 0) }
}

func fmtTime(_ t: Double) -> String {
    guard t.isFinite, t > 0 else { return "0:00" }
    let s = Int(t)
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}

func dlnaFlags(_ kind: MediaKind) -> String {
    kind == .image
        ? "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=00f00000000000000000000000000000"
        : "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
}

func hostString(_ host: NWEndpoint.Host) -> String? {
    switch host {
    case .ipv4(let a): return a.rawValue.map { String($0) }.joined(separator: ".")
    case .ipv6(let a): return "\(a)"
    case .name(let n, _): return n
    @unknown default: return nil
    }
}

/// Адрес Mac, с которого система пойдёт к указанному устройству (нужен для ссылок на файлы).
func sourceIP(toward host: String) -> String? {
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = UInt16(1900).bigEndian
    guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return nil }
    let r = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard r == 0 else { return nil }
    var local = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let g = withUnsafeMutablePointer(to: &local) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
    }
    guard g == 0 else { return nil }
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    inet_ntop(AF_INET, &local.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
    return String(cString: buf)
}

/// IPv4-адреса Mac во всех активных сетях (Wi-Fi, Ethernet).
func localIPv4Addresses() -> [in_addr] {
    var result: [in_addr] = []
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
    defer { freeifaddrs(ifaddr) }
    for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let flags = Int32(ptr.pointee.ifa_flags)
        guard let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
              (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0, (flags & IFF_MULTICAST) != 0 else { continue }
        let name = String(cString: ptr.pointee.ifa_name)
        if name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw") { continue }
        let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        result.append(a)
    }
    return result
}

/// Тип файла: видео, аудио или фото, и MIME-тип для телевизора.
func mediaInfo(for url: URL) -> (MediaKind, String)? {
    let ext = url.pathExtension.lowercased()
    switch ext {
    case "mp4", "m4v": return (.video, "video/mp4")
    case "mov": return (.video, "video/quicktime")
    case "mkv": return (.video, "video/x-matroska")
    case "avi": return (.video, "video/x-msvideo")
    case "webm": return (.video, "video/webm")
    case "ts", "m2ts", "mts": return (.video, "video/mp2t")
    case "wmv": return (.video, "video/x-ms-wmv")
    case "mpg", "mpeg": return (.video, "video/mpeg")
    case "3gp": return (.video, "video/3gpp")
    case "m3u8": return (.video, "application/x-mpegURL")
    case "mp3": return (.audio, "audio/mpeg")
    case "m4a": return (.audio, "audio/mp4")
    case "aac": return (.audio, "audio/aac")
    case "flac": return (.audio, "audio/flac")
    case "wav": return (.audio, "audio/wav")
    case "ogg", "opus": return (.audio, "audio/ogg")
    case "wma": return (.audio, "audio/x-ms-wma")
    case "jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "tif", "tiff", "bmp":
        return (.image, "image/jpeg")
    default:
        if url.isFileURL, let t = UTType(filenameExtension: ext) {
            if t.conforms(to: .movie) { return (.video, "video/mp4") }
            if t.conforms(to: .audio) { return (.audio, "audio/mpeg") }
            if t.conforms(to: .image) { return (.image, "image/jpeg") }
        }
        return nil
    }
}

/// Фото переводятся в JPEG до 4K: телевизоры не понимают HEIC и часто игнорируют поворот из EXIF.
func prepareImage(_ src: URL) -> URL? {
    guard let s = CGImageSourceCreateWithURL(src as CFURL, nil) else { return nil }
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 3840
    ]
    guard let img = CGImageSourceCreateThumbnailAtIndex(s, 0, opts as CFDictionary) else { return nil }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TVCast", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let out = dir.appendingPathComponent(UUID().uuidString + ".jpg")
    guard let d = CGImageDestinationCreateWithURL(out as CFURL, "public.jpeg" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(d, img, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    return CGImageDestinationFinalize(d) ? out : nil
}

func youTubeID(_ u: URL) -> String? {
    let host = u.host?.lowercased() ?? ""
    if host.hasSuffix("youtu.be") { return u.pathComponents.dropFirst().first }
    guard host.contains("youtube.com") else { return nil }
    if let v = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "v" })?.value {
        return v
    }
    let parts = u.pathComponents
    if let i = parts.firstIndex(where: { ["shorts", "embed", "live"].contains($0) }), i + 1 < parts.count {
        return parts[i + 1]
    }
    return nil
}

// MARK: - Локальный HTTP-сервер: отдаёт файлы телевизору (с поддержкой перемотки)

final class MediaServer {
    static let shared = MediaServer()
    private let q = DispatchQueue(label: "kg.produmano.tvcast.server")
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var tokens: [String: (url: URL, mime: String, kind: MediaKind)] = [:]
    private var byPath: [String: String] = [:]

    func start() { q.async { self.listen(preferred: 47810) } }

    private func listen(preferred: UInt16?) {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let l: NWListener
        do {
            if let p = preferred, let np = NWEndpoint.Port(rawValue: p) {
                l = try NWListener(using: params, on: np)
            } else {
                l = try NWListener(using: params)
            }
        } catch {
            if preferred != nil { listen(preferred: nil) }
            return
        }
        listener = l
        l.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                self.port = l.port?.rawValue ?? 0
            case .failed:
                l.cancel()
                self.listener = nil
                self.port = 0
                if preferred != nil {
                    self.listen(preferred: nil)
                } else {
                    self.q.asyncAfter(deadline: .now() + 3) { self.listen(preferred: nil) }
                }
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.serve(c) }
        l.start(queue: q)
    }

    func url(for file: URL, mime: String, kind: MediaKind, host: String) -> URL? {
        q.sync { () -> URL? in
            guard port != 0 else { return nil }
            let token = byPath[file.path] ?? String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()
            byPath[file.path] = token
            tokens[token] = (file, mime, kind)
            var ext = file.pathExtension.lowercased()
            if ext.isEmpty { ext = "bin" }
            let h = host.contains(":") ? "[\(host)]" : host
            return URL(string: "http://\(h):\(port)/m/\(token)/media.\(ext)")
        }
    }

    private func serve(_ c: NWConnection) {
        c.start(queue: q)
        readHead(c, Data())
    }

    private func readHead(_ c: NWConnection, _ acc: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] d, _, done, err in
            guard let self else { c.cancel(); return }
            var buf = acc
            if let d { buf.append(d) }
            if let r = buf.range(of: Data([13, 10, 13, 10])) {
                self.respond(c, String(decoding: buf[buf.startIndex..<r.lowerBound], as: UTF8.self))
            } else if err != nil || done || buf.count > 65536 {
                c.cancel()
            } else {
                self.readHead(c, buf)
            }
        }
    }

    private func simple(_ c: NWConnection, _ status: String, extra: String = "") {
        let s = "HTTP/1.1 \(status)\r\n\(extra)Content-Length: 0\r\nConnection: close\r\n\r\n"
        c.send(content: Data(s.utf8), completion: .contentProcessed { _ in c.cancel() })
    }

    private func respond(_ c: NWConnection, _ head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { simple(c, "400 Bad Request"); return }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1])
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            if let i = l.firstIndex(of: ":") {
                let k = l[..<i].trimmingCharacters(in: .whitespaces).lowercased()
                headers[k] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let comps = path.split(separator: "/")
        guard comps.count >= 2, comps[0] == "m", let entry = tokens[String(comps[1])] else {
            simple(c, "404 Not Found"); return
        }
        guard method == "GET" || method == "HEAD" else { simple(c, "405 Method Not Allowed"); return }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: entry.url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let fh = try? FileHandle(forReadingFrom: entry.url) else {
            simple(c, "404 Not Found"); return
        }

        var start: Int64 = 0
        var end: Int64 = size - 1
        var partial = false
        if let r = headers["range"], r.lowercased().hasPrefix("bytes="), size > 0 {
            let spec = r.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
            let ab = spec.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            if ab.count == 2 {
                if ab[0].isEmpty, let n = Int64(ab[1]) {
                    start = max(0, size - n); partial = true
                } else if let a = Int64(ab[0]) {
                    start = a
                    if let b = Int64(ab[1]) { end = min(b, size - 1) }
                    partial = true
                }
            }
        }
        if partial && start > end {
            try? fh.close()
            simple(c, "416 Range Not Satisfiable", extra: "Content-Range: bytes */\(size)\r\n")
            return
        }
        let length = max(0, end - start + 1)
        var h = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        h += "Content-Type: \(entry.mime)\r\n"
        h += "Content-Length: \(length)\r\n"
        h += "Accept-Ranges: bytes\r\n"
        if partial { h += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
        h += "transferMode.dlna.org: \(entry.kind == .image ? "Interactive" : "Streaming")\r\n"
        h += "contentFeatures.dlna.org: \(dlnaFlags(entry.kind))\r\n"
        h += "Access-Control-Allow-Origin: *\r\n"
        h += "Connection: close\r\n"
        h += "Server: macOS UPnP/1.0 TVCast/1.0\r\n\r\n"
        c.send(content: Data(h.utf8), completion: .contentProcessed { [weak self] err in
            guard err == nil, method == "GET", length > 0, let self else { try? fh.close(); c.cancel(); return }
            self.pump(c, fh, offset: start, remaining: length)
        })
    }

    private func pump(_ c: NWConnection, _ fh: FileHandle, offset: Int64, remaining: Int64) {
        let n = Int(min(remaining, 1 << 20))
        let data: Data
        do {
            try fh.seek(toOffset: UInt64(offset))
            data = try fh.read(upToCount: n) ?? Data()
        } catch {
            try? fh.close(); c.cancel(); return
        }
        if data.isEmpty { try? fh.close(); c.cancel(); return }
        let left = remaining - Int64(data.count)
        c.send(content: data, completion: .contentProcessed { [weak self] err in
            if err != nil || left <= 0 { try? fh.close(); c.cancel(); return }
            self?.pump(c, fh, offset: offset + Int64(data.count), remaining: left)
        })
    }
}

// MARK: - Поиск DLNA-телевизоров (SSDP)

enum SSDP {
    /// Рассылает M-SEARCH во все сети Mac и собирает ответы.
    static func search(targets: [String], timeout: TimeInterval = 3.5,
                       found: @escaping (_ location: String, _ st: String) -> Void,
                       done: @escaping (_ sendFailed: Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { DispatchQueue.main.async { done(true) }; return }
            defer { close(fd) }
            var ttl: UInt8 = 4
            setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
            var tv = timeval(tv_sec: 0, tv_usec: 250_000)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = UInt16(1900).bigEndian
            inet_pton(AF_INET, "239.255.255.250", &dest.sin_addr)

            let ifaces = localIPv4Addresses()
            var sentOK = 0

            func sendAll() {
                for st in targets {
                    let msg = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: \(st)\r\nUSER-AGENT: macOS UPnP/1.1 TVCast/1.0\r\n\r\n"
                    let bytes = Array(msg.utf8)
                    let send = {
                        let n = withUnsafePointer(to: &dest) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                        if n > 0 { sentOK += 1 }
                    }
                    if ifaces.isEmpty {
                        send()
                    } else {
                        for var a in ifaces {
                            setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &a, socklen_t(MemoryLayout<in_addr>.size))
                            send()
                        }
                    }
                }
            }

            sendAll()
            let started = Date()
            var resent = false
            var buf = [UInt8](repeating: 0, count: 4096)
            let cap = buf.count
            while Date().timeIntervalSince(started) < timeout {
                if !resent && Date().timeIntervalSince(started) > 1.2 { sendAll(); resent = true }
                let n = recv(fd, &buf, cap, 0)
                guard n > 0 else { continue }
                let text = String(decoding: buf[0..<n], as: UTF8.self)
                var location = "", st = ""
                for line in text.components(separatedBy: "\r\n") {
                    guard let i = line.firstIndex(of: ":") else { continue }
                    let k = line[..<i].trimmingCharacters(in: .whitespaces).uppercased()
                    let v = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
                    if k == "LOCATION" { location = v }
                    if k == "ST" || k == "NT" { st = v }
                }
                if !location.isEmpty { found(location, st) }
            }
            let failed = sentOK == 0
            DispatchQueue.main.async { done(failed) }
        }
    }
}

/// Разбор описания UPnP-устройства (description.xml).
final class DeviceDescription: NSObject, XMLParserDelegate {
    var friendlyName = "", manufacturer = "", modelName = "", udn = "", urlBase = ""
    var services: [(type: String, control: String)] = []
    private var text = ""
    private var curType = "", curControl = ""

    static func parse(_ data: Data) -> DeviceDescription {
        let d = DeviceDescription()
        let p = XMLParser(data: data)
        p.delegate = d
        p.parse()
        return d
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        text = ""
        if local(elementName) == "service" { curType = ""; curControl = "" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch local(elementName) {
        case "friendlyName": if friendlyName.isEmpty { friendlyName = t }
        case "manufacturer": if manufacturer.isEmpty { manufacturer = t }
        case "modelName": if modelName.isEmpty { modelName = t }
        case "UDN": if udn.isEmpty { udn = t }
        case "URLBase": urlBase = t
        case "serviceType": curType = t
        case "controlURL": curControl = t
        case "service": services.append((curType, curControl))
        default: break
        }
        text = ""
    }

    private func local(_ n: String) -> String { String(n.split(separator: ":").last ?? Substring(n)) }
}

// MARK: - DLNA (UPnP AVTransport): Samsung, LG, Sony, Philips, Xiaomi, Hisense, TCL и другие

func soap(_ url: URL, _ service: String, _ action: String, _ args: [(String, String)],
          _ completion: ((String?, String?) -> Void)? = nil) {
    var body = "<?xml version=\"1.0\" encoding=\"utf-8\"?>"
    body += "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">"
    body += "<s:Body><u:\(action) xmlns:u=\"\(service)\">"
    for (k, v) in args { body += "<\(k)>\(xmlEscape(v))</\(k)>" }
    body += "</u:\(action)></s:Body></s:Envelope>"
    var req = URLRequest(url: url, timeoutInterval: 8)
    req.httpMethod = "POST"
    req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
    req.setValue("\"\(service)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
    req.httpBody = Data(body.utf8)
    URLSession.shared.dataTask(with: req) { d, r, e in
        let text = d.map { String(decoding: $0, as: UTF8.self) }
        let code = (r as? HTTPURLResponse)?.statusCode ?? 0
        DispatchQueue.main.async {
            if e == nil && code == 200 {
                completion?(text, nil)
            } else {
                let reason = text.flatMap { tagValue("errorDescription", $0) ?? tagValue("errorCode", $0) }
                completion?(text, reason ?? e?.localizedDescription ?? "HTTP \(code)")
            }
        }
    }.resume()
}

func didl(_ item: MediaItem, _ url: URL) -> String {
    let cls: String
    switch item.kind {
    case .video: cls = "object.item.videoItem"
    case .audio: cls = "object.item.audioItem.musicTrack"
    case .image: cls = "object.item.imageItem.photo"
    }
    return "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\" xmlns:dlna=\"urn:schemas-dlna-org:metadata-1-0/\">"
        + "<item id=\"1\" parentID=\"0\" restricted=\"1\">"
        + "<dc:title>\(xmlEscape(item.title))</dc:title>"
        + "<upnp:class>\(cls)</upnp:class>"
        + "<res protocolInfo=\"http-get:*:\(item.mime):\(dlnaFlags(item.kind))\">\(xmlEscape(url.absoluteString))</res>"
        + "</item></DIDL-Lite>"
}

final class DLNARenderer: Renderer {
    let dev: TVDevice
    var onStatus: ((RendererStatus) -> Void)?
    private var pollCount = 0

    init(_ d: TVDevice) { dev = d }

    func localAddress(_ done: @escaping (String?) -> Void) {
        let h = dev.host
        DispatchQueue.global().async {
            let ip = sourceIP(toward: h)
            DispatchQueue.main.async { done(ip) }
        }
    }

    private func av(_ action: String, _ args: [(String, String)] = [], _ cb: ((String?, String?) -> Void)? = nil) {
        guard let u = dev.avTransportURL else { cb?(nil, T("у телевизора нет AVTransport", "the TV has no AVTransport")); return }
        soap(u, dev.avTransportType, action, [("InstanceID", "0")] + args, cb)
    }

    func load(_ item: MediaItem, url: URL) {
        let meta = didl(item, url)
        av("Stop") { _, _ in
            self.av("SetAVTransportURI", [("CurrentURI", url.absoluteString), ("CurrentURIMetaData", meta)]) { _, err in
                guard err != nil else { self.startPlay(); return }
                // Некоторые телевизоры не принимают метаданные: пробуем без них.
                self.av("SetAVTransportURI", [("CurrentURI", url.absoluteString), ("CurrentURIMetaData", "")]) { _, err2 in
                    if let err2 {
                        self.onStatus?(RendererStatus(error: T("Телевизор не принял файл (\(err2)). Проверьте формат: лучше всего подходит MP4 (H.264).", "The TV rejected the file (\(err2)). Check the format: MP4 (H.264) works best.")))
                    } else {
                        self.startPlay()
                    }
                }
            }
        }
    }

    private func startPlay(attempt: Int = 0) {
        onStatus?(RendererStatus(state: .loading))
        av("Play", [("Speed", "1")]) { _, err in
            if err != nil && attempt < 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.startPlay(attempt: attempt + 1) }
            } else {
                self.poll()
            }
        }
    }

    func play() { av("Play", [("Speed", "1")]) { _, _ in self.poll() } }
    func pause() { av("Pause") { _, _ in self.poll() } }
    func stop() { av("Stop") }
    func seek(_ seconds: Double) { av("Seek", [("Unit", "REL_TIME"), ("Target", hms(seconds))]) { _, _ in self.poll() } }

    func setVolume(_ v: Double) {
        guard let u = dev.renderingURL else { return }
        soap(u, dev.renderingType, "SetVolume",
             [("InstanceID", "0"), ("Channel", "Master"), ("DesiredVolume", String(Int((v * 100).rounded())))])
    }

    func poll() {
        av("GetTransportInfo") { xml, _ in
            guard let xml, let st = tagValue("CurrentTransportState", xml) else { return }
            var s = RendererStatus()
            switch st {
            case "PLAYING": s.state = .playing
            case "PAUSED_PLAYBACK", "PAUSED_RECORDING": s.state = .paused
            case "TRANSITIONING": s.state = .loading
            case "STOPPED", "NO_MEDIA_PRESENT": s.state = .stopped
            default: return
            }
            self.onStatus?(s)
        }
        av("GetPositionInfo") { xml, _ in
            guard let xml else { return }
            var s = RendererStatus()
            s.position = parseHMS(tagValue("RelTime", xml))
            s.duration = parseHMS(tagValue("TrackDuration", xml))
            self.onStatus?(s)
        }
        pollCount += 1
        if pollCount % 3 == 1, let u = dev.renderingURL {
            soap(u, dev.renderingType, "GetVolume", [("InstanceID", "0"), ("Channel", "Master")]) { xml, _ in
                if let x = xml, let v = tagValue("CurrentVolume", x), let n = Double(v) {
                    self.onStatus?(RendererStatus(volume: max(0, min(1, n / 100))))
                }
            }
        }
    }

    func close() {}
}

// MARK: - Chromecast (Google Cast): Android TV, Google TV, Xiaomi, TCL, Haier и приставки Chromecast

func castFrame(src: String, dst: String, ns: String, payload: String) -> Data {
    var d = Data()
    func varint(_ value: UInt64) {
        var v = value
        while v >= 0x80 { d.append(UInt8(v & 0x7f) | 0x80); v >>= 7 }
        d.append(UInt8(v))
    }
    func str(_ field: UInt64, _ s: String) {
        let b = Data(s.utf8)
        varint(field << 3 | 2); varint(UInt64(b.count)); d.append(b)
    }
    varint(1 << 3); varint(0)      // protocol_version = CASTV2_1_0
    str(2, src)                    // source_id
    str(3, dst)                    // destination_id
    str(4, ns)                     // namespace
    varint(5 << 3); varint(0)      // payload_type = STRING
    str(6, payload)                // payload_utf8
    var len = UInt32(d.count).bigEndian
    return Data(bytes: &len, count: 4) + d
}

func parseCastFrame(_ raw: Data) -> (src: String, ns: String, payload: String)? {
    let data = [UInt8](raw)
    var i = 0
    var src = "", ns = "", payload = ""
    func varint() -> UInt64? {
        var r: UInt64 = 0, shift: UInt64 = 0
        while i < data.count {
            let b = data[i]; i += 1
            r |= UInt64(b & 0x7f) << shift
            if b & 0x80 == 0 { return r }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }
    while i < data.count {
        guard let key = varint() else { return nil }
        let field = key >> 3, wire = key & 7
        switch wire {
        case 0: guard varint() != nil else { return nil }
        case 1: i += 8
        case 5: i += 4
        case 2:
            guard let l = varint() else { return nil }
            let end = i + Int(l)
            guard end <= data.count else { return nil }
            let s = String(decoding: data[i..<end], as: UTF8.self)
            i = end
            switch field {
            case 2: src = s
            case 4: ns = s
            case 6: payload = s
            default: break
            }
        default: return nil
        }
    }
    return (src, ns, payload)
}

final class CastRenderer: Renderer {
    static let appId   = "CC1AD845"   // стандартный медиаплеер Chromecast
    static let nsConn  = "urn:x-cast:com.google.cast.tp.connection"
    static let nsHeart = "urn:x-cast:com.google.cast.tp.heartbeat"
    static let nsRecv  = "urn:x-cast:com.google.cast.receiver"
    static let nsMedia = "urn:x-cast:com.google.cast.media"

    let endpoint: NWEndpoint
    var onStatus: ((RendererStatus) -> Void)?
    private var conn: NWConnection?
    private var ready = false
    private var waiters: [(String?) -> Void] = []
    private var localIP: String?
    private var buffer = Data()
    private var transportId: String?
    private var connectedTransport: String?
    private var sessionId: String?
    private var mediaSessionId: Int?
    private var reqId = 1
    private var pending: (MediaItem, URL)?
    private var heartbeat: Timer?
    private var launching = false

    init(_ ep: NWEndpoint) { endpoint = ep }

    func localAddress(_ done: @escaping (String?) -> Void) {
        if ready { done(localIP); return }
        waiters.append(done)
        if conn == nil { connect() }
    }

    private func connect() {
        let tls = NWProtocolTLS.Options()
        // У Chromecast самоподписанный сертификат.
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in complete(true) }, .main)
        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
        let c = NWConnection(to: endpoint, using: params)
        conn = c
        c.stateUpdateHandler = { [weak self] st in
            guard let self, self.conn === c else { return }
            switch st {
            case .ready:
                self.ready = true
                if case .hostPort(let host, _)? = c.currentPath?.localEndpoint { self.localIP = hostString(host) }
                self.send(Self.nsConn, ["type": "CONNECT"])
                self.send(Self.nsRecv, ["type": "GET_STATUS", "requestId": self.nextId()])
                self.heartbeat?.invalidate()
                self.heartbeat = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                    self?.send(Self.nsHeart, ["type": "PING"])
                }
                let w = self.waiters
                self.waiters = []
                w.forEach { $0(self.localIP) }
            case .failed(let e):
                self.fail(T("Нет связи с Chromecast: ", "Can't reach Chromecast: ") + e.localizedDescription, always: true)
            case .waiting(let e):
                self.fail(T("Chromecast недоступен: ", "Chromecast is unavailable: ") + e.localizedDescription)
            default: break
            }
        }
        c.start(queue: .main)
        receive(on: c)
    }

    private func fail(_ msg: String, always: Bool = false) {
        let hadPending = pending != nil || !waiters.isEmpty
        reset()
        let w = waiters
        waiters = []
        w.forEach { $0(nil) }
        if hadPending || always { onStatus?(RendererStatus(error: msg)) }
    }

    private func reset() {
        heartbeat?.invalidate(); heartbeat = nil
        conn?.stateUpdateHandler = nil
        conn?.cancel()
        conn = nil
        ready = false
        buffer = Data()
        transportId = nil; connectedTransport = nil; sessionId = nil; mediaSessionId = nil
        launching = false
        pending = nil
    }

    private func nextId() -> Int { reqId += 1; return reqId }

    private func send(_ ns: String, _ obj: [String: Any], to dst: String = "receiver-0") {
        guard let c = conn,
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return }
        c.send(content: castFrame(src: "sender-0", dst: dst, ns: ns, payload: s), completion: .contentProcessed { _ in })
    }

    private func receive(on c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] d, _, done, err in
            guard let self, self.conn === c else { return }
            if let d, !d.isEmpty { self.buffer.append(d); self.drain() }
            if err != nil || done {
                self.fail(T("Соединение с Chromecast закрыто", "Chromecast connection closed"))
                return
            }
            self.receive(on: c)
        }
    }

    private func drain() {
        while buffer.count >= 4 {
            let b = [UInt8](buffer.prefix(4))
            let len = Int(b[0]) << 24 | Int(b[1]) << 16 | Int(b[2]) << 8 | Int(b[3])
            guard buffer.count >= 4 + len else { return }
            let msg = buffer.subdata(in: buffer.startIndex + 4 ..< buffer.startIndex + 4 + len)
            buffer = Data(buffer.dropFirst(4 + len))
            handle(msg)
        }
    }

    private func handle(_ msg: Data) {
        guard let m = parseCastFrame(msg),
              let data = m.payload.data(using: .utf8),
              let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = j["type"] as? String else { return }
        switch type {
        case "PING":
            send(Self.nsHeart, ["type": "PONG"], to: m.src)
        case "CLOSE":
            if m.src == transportId {
                transportId = nil; connectedTransport = nil; mediaSessionId = nil
                onStatus?(RendererStatus(state: .stopped))
            }
        case "RECEIVER_STATUS":
            let status = j["status"] as? [String: Any]
            if let vol = status?["volume"] as? [String: Any], let lvl = (vol["level"] as? NSNumber)?.doubleValue {
                onStatus?(RendererStatus(volume: lvl))
            }
            let apps = status?["applications"] as? [[String: Any]] ?? []
            if let app = apps.first(where: { ($0["appId"] as? String) == Self.appId }),
               let tid = app["transportId"] as? String {
                transportId = tid
                sessionId = app["sessionId"] as? String
                launching = false
                if connectedTransport != tid {
                    connectedTransport = tid
                    send(Self.nsConn, ["type": "CONNECT"], to: tid)
                }
                if let p = pending { pending = nil; sendLoad(p.0, p.1) }
            } else {
                transportId = nil; connectedTransport = nil; mediaSessionId = nil
                if pending != nil && !launching { launch() }
            }
        case "LAUNCH_ERROR":
            pending = nil; launching = false
            onStatus?(RendererStatus(error: T("Chromecast не запустил плеер. Попробуйте ещё раз.", "Chromecast didn't start the player. Please try again.")))
        case "MEDIA_STATUS":
            guard let st = (j["status"] as? [[String: Any]])?.first else { return }
            if let id = (st["mediaSessionId"] as? NSNumber)?.intValue { mediaSessionId = id }
            var s = RendererStatus()
            if let t = (st["currentTime"] as? NSNumber)?.doubleValue { s.position = t }
            if let media = st["media"] as? [String: Any], let d = (media["duration"] as? NSNumber)?.doubleValue { s.duration = d }
            switch st["playerState"] as? String {
            case "PLAYING": s.state = .playing
            case "PAUSED": s.state = .paused
            case "BUFFERING", "LOADING": s.state = .loading
            case "IDLE":
                switch st["idleReason"] as? String {
                case "FINISHED": s.finished = true; s.state = .stopped
                case "ERROR": s.error = T("Chromecast не смог воспроизвести файл. Подходят MP4 (H.264), WebM, MP3 и фото.", "Chromecast couldn't play the file. MP4 (H.264), WebM, MP3 and photos work.")
                case .some: s.state = .stopped
                case .none: break
                }
            default: break
            }
            onStatus?(s)
        case "LOAD_FAILED", "LOAD_CANCELLED", "INVALID_REQUEST":
            onStatus?(RendererStatus(error: T("Chromecast не открыл файл. Подходят MP4 (H.264), WebM, MP3 и фото.", "Chromecast couldn't open the file. MP4 (H.264), WebM, MP3 and photos work.")))
        default:
            break
        }
    }

    private func launch() {
        launching = true
        send(Self.nsRecv, ["type": "LAUNCH", "appId": Self.appId, "requestId": nextId()])
    }

    private func sendLoad(_ item: MediaItem, _ url: URL) {
        guard let tid = transportId else { pending = (item, url); return }
        let metaType: Int
        switch item.kind {
        case .video: metaType = 0
        case .audio: metaType = 3
        case .image: metaType = 4
        }
        let media: [String: Any] = [
            "contentId": url.absoluteString,
            "contentUrl": url.absoluteString,
            "streamType": "BUFFERED",
            "contentType": item.mime,
            "metadata": ["metadataType": metaType, "title": item.title]
        ]
        send(Self.nsMedia, ["type": "LOAD", "requestId": nextId(), "media": media, "autoplay": true, "currentTime": 0], to: tid)
        onStatus?(RendererStatus(state: .loading))
    }

    private func media(_ type: String, _ extra: [String: Any] = [:]) {
        guard let tid = transportId, let msid = mediaSessionId else { return }
        var o: [String: Any] = ["type": type, "requestId": nextId(), "mediaSessionId": msid]
        for (k, v) in extra { o[k] = v }
        send(Self.nsMedia, o, to: tid)
    }

    func load(_ item: MediaItem, url: URL) {
        pending = (item, url)
        if let tid = transportId, connectedTransport == tid {
            pending = nil
            sendLoad(item, url)
        } else if !launching {
            launch()
        }
    }

    func play() { media("PLAY") }
    func pause() { media("PAUSE") }
    func seek(_ seconds: Double) { media("SEEK", ["currentTime": seconds]) }

    func stop() {
        media("STOP")
        if let sid = sessionId { send(Self.nsRecv, ["type": "STOP", "sessionId": sid, "requestId": nextId()]) }
    }

    func setVolume(_ v: Double) {
        send(Self.nsRecv, ["type": "SET_VOLUME", "volume": ["level": v], "requestId": nextId()])
    }

    func poll() {
        if let tid = transportId { send(Self.nsMedia, ["type": "GET_STATUS", "requestId": nextId()], to: tid) }
    }

    func close() {
        if conn != nil { send(Self.nsConn, ["type": "CLOSE"]) }
        let w = waiters
        reset()
        waiters = []
        w.forEach { $0(nil) }
    }
}

// MARK: - Модель приложения

final class AppModel: ObservableObject {
    @Published var devices: [TVDevice] = []
    @Published var scanning = false
    @Published var selectedID: String? {
        didSet { UserDefaults.standard.set(selectedID, forKey: "selectedDevice") }
    }
    @Published var queue: [MediaItem] = []
    @Published var index = 0
    @Published var state: PlayState = .idle { didSet { updateActivity() } }
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var volume: Double = -1
    @Published var message: String?

    private var started = false
    private var renderer: Renderer?
    private var rendererDeviceID: String?
    private var castBrowser: NWBrowser?
    private var dialByHost: [String: URL] = [:]
    private var pollTimer: Timer?
    private var sawPlaying = false
    private var userStopped = false
    private var pendingStart = false
    private var loadToken = UUID()
    private var seekHold = Date.distantPast
    private var volumeHold = Date.distantPast
    private var volumeWork: DispatchWorkItem?
    private var activity: NSObjectProtocol?
    private var preparedImages: [String: URL] = [:]

    var selectedDevice: TVDevice? { devices.first { $0.id == selectedID } }
    var current: MediaItem? { queue.indices.contains(index) ? queue[index] : nil }

    var stateText: String {
        switch state {
        case .idle: return T("Готово", "Ready")
        case .loading: return T("Загрузка…", "Loading…")
        case .playing: return current?.kind == .image ? T("На экране", "On screen") : T("Играет", "Playing")
        case .paused: return T("Пауза", "Paused")
        case .stopped: return T("Остановлено", "Stopped")
        case .error: return T("Ошибка", "Error")
        }
    }

    var isActive: Bool { state == .loading || state == .playing || state == .paused }

    func start() {
        guard !started else { return }
        started = true
        selectedID = UserDefaults.standard.string(forKey: "selectedDevice")
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("TVCast"))
        MediaServer.shared.start()
        startCastBrowser()
        refresh()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self, self.isActive else { return }
            self.renderer?.poll()
        }
    }

    // MARK: Поиск устройств

    func refresh() {
        guard !scanning else { return }
        scanning = true
        var seen = Set<String>()
        var fresh = Set<String>()
        SSDP.search(targets: ["urn:schemas-upnp-org:device:MediaRenderer:1",
                              "urn:schemas-upnp-org:service:AVTransport:1",
                              "urn:dial-multiscreen-org:service:dial:1"],
                    found: { [weak self] location, st in
            DispatchQueue.main.async {
                guard let self, seen.insert(location).inserted else { return }
                self.fetchDescription(location, isDial: st.lowercased().contains("dial")) { id in fresh.insert(id) }
            }
        }, done: { [weak self] failed in
            guard let self else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                self.scanning = false
                // Убираем DLNA-устройства, которые больше не отвечают.
                self.devices.removeAll { $0.kind == .dlna && !fresh.contains($0.id) && $0.id != self.selectedID }
                if failed {
                    self.message = T("Нет доступа к локальной сети. Откройте Системные настройки → Конфиденциальность и безопасность → Локальная сеть и включите «На телевизор».", "No local network access. Open System Settings → Privacy & Security → Local Network and turn on «На телевизор».")
                }
                self.autoSelect()
            }
        })
    }

    private func fetchDescription(_ location: String, isDial: Bool, found: @escaping (String) -> Void) {
        guard let url = URL(string: location) else { return }
        URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: 4)) { [weak self] d, r, _ in
            guard let d else { return }
            let appURL = (r as? HTTPURLResponse)?.value(forHTTPHeaderField: "Application-URL")
            let desc = DeviceDescription.parse(d)
            DispatchQueue.main.async {
                guard let self else { return }
                let host = url.host ?? ""
                if let a = appURL, let au = URL(string: a) {
                    self.dialByHost[host] = au
                    for i in self.devices.indices where self.devices[i].host == host { self.devices[i].dialURL = au }
                }
                if let id = self.addDLNA(desc, location: url) { found(id) }
            }
        }.resume()
    }

    @discardableResult
    private func addDLNA(_ desc: DeviceDescription, location: URL) -> String? {
        guard let av = desc.services.first(where: { $0.type.contains(":AVTransport:") }) else { return nil }
        let base = URL(string: desc.urlBase) ?? location
        let host = location.host ?? ""
        let id = "dlna:" + (desc.udn.isEmpty ? location.absoluteString : desc.udn)
        var dev = TVDevice(id: id,
                           name: desc.friendlyName.isEmpty ? host : desc.friendlyName,
                           subtitle: [desc.manufacturer, desc.modelName].filter { !$0.isEmpty }.joined(separator: " ") + " · DLNA",
                           kind: .dlna)
        dev.host = host
        dev.avTransportURL = URL(string: av.control, relativeTo: base)?.absoluteURL
        dev.avTransportType = av.type
        if let rc = desc.services.first(where: { $0.type.contains(":RenderingControl:") }) {
            dev.renderingURL = URL(string: rc.control, relativeTo: base)?.absoluteURL
            dev.renderingType = rc.type
        }
        dev.dialURL = dialByHost[host]
        if let i = devices.firstIndex(where: { $0.id == id }) {
            devices[i] = dev
        } else {
            devices.append(dev)
            sortDevices()
        }
        autoSelect()
        return id
    }

    private func startCastBrowser() {
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_googlecast._tcp", domain: nil), using: NWParameters())
        b.browseResultsChangedHandler = { [weak self] results, _ in
            DispatchQueue.main.async { self?.updateCast(results) }
        }
        b.start(queue: .main)
        castBrowser = b
    }

    private func updateCast(_ results: Set<NWBrowser.Result>) {
        var list: [TVDevice] = []
        for r in results {
            var name = "Chromecast", model = "Chromecast", rid = "\(r.endpoint)"
            if case .bonjour(let txt) = r.metadata {
                if let fn = txt["fn"], !fn.isEmpty { name = fn }
                if let md = txt["md"], !md.isEmpty { model = md }
                if let i = txt["id"], !i.isEmpty { rid = i }
            }
            var d = TVDevice(id: "cast:" + rid, name: name, subtitle: model + " · Chromecast", kind: .cast)
            d.castEndpoint = r.endpoint
            list.append(d)
        }
        devices = devices.filter { $0.kind != .cast } + list
        sortDevices()
        autoSelect()
    }

    private func sortDevices() {
        devices.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func autoSelect() {
        if selectedDevice == nil && devices.count == 1 { selectedID = devices[0].id }
        if pendingStart, selectedDevice != nil { pendingStart = false; startCurrent() }
    }

    func select(_ d: TVDevice) {
        guard selectedID != d.id else { return }
        if isActive { renderer?.stop() }
        selectedID = d.id
        message = nil
        if !queue.isEmpty && (isActive || pendingStart || state == .error) {
            pendingStart = false
            startCurrent()
        } else {
            state = .idle
        }
    }

    // MARK: Отправка

    func playFiles(_ urls: [URL]) {
        start()
        var items: [MediaItem] = []
        for u in expand(urls) {
            guard let info = mediaInfo(for: u) else { continue }
            items.append(MediaItem(title: u.deletingPathExtension().lastPathComponent, kind: info.0, mime: info.1, file: u, remote: nil))
        }
        guard !items.isEmpty else {
            message = T("Это не похоже на видео, фото или музыку.", "This doesn't look like a video, photo or music.")
            return
        }
        queue = items
        index = 0
        startCurrent()
    }

    private func expand(_ urls: [URL]) -> [URL] {
        var out: [URL] = []
        let fm = FileManager.default
        for u in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let inside = (try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                out += inside.filter { mediaInfo(for: $0) != nil }
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            } else {
                out.append(u)
            }
        }
        return out
    }

    func sendLink(_ raw: String) {
        start()
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            message = T("Это не похоже на ссылку.", "This doesn't look like a link.")
            return
        }
        if let vid = youTubeID(url) { openYouTube(vid); return }
        let info = mediaInfo(for: url) ?? (.video, "video/mp4")
        let title = url.deletingPathExtension().lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        queue = [MediaItem(title: title.isEmpty ? (url.host ?? T("Видео", "Video")) : title, kind: info.0, mime: info.1, file: nil, remote: url)]
        index = 0
        startCurrent()
    }

    func sendClipboard() {
        let pb = NSPasteboard.general
        if let files = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty {
            playFiles(files)
        } else if let s = pb.string(forType: .string), !s.isEmpty {
            sendLink(s)
        } else {
            message = T("В буфере обмена нет ссылки или файлов.", "No link or files on the clipboard.")
        }
    }

    /// YouTube открывается в приложении YouTube на телевизоре через протокол DIAL.
    private func openYouTube(_ id: String) {
        guard let dev = selectedDevice else { message = T("Сначала выберите телевизор.", "Choose a TV first."); return }
        guard let dial = dev.dialURL ?? dialByHost[dev.host] else {
            message = dev.kind == .cast
                ? T("YouTube на Chromecast запускается из приложения YouTube на телефоне кнопкой «Трансляция». Сюда можно отправлять прямые ссылки на видеофайлы.", "To play YouTube on Chromecast, use the Cast button in the YouTube app on your phone. Here you can send direct links to video files.")
                : T("Этот телевизор не открывает YouTube по сети. Сюда можно отправлять прямые ссылки на видеофайлы (.mp4, .m3u8).", "This TV can't open YouTube over the network. You can send direct links to video files (.mp4, .m3u8).")
            return
        }
        var req = URLRequest(url: dial.appendingPathComponent("YouTube"), timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("text/plain; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("v=\(id)".utf8)
        message = T("Открываю YouTube на телевизоре…", "Opening YouTube on the TV…")
        URLSession.shared.dataTask(with: req) { [weak self] _, r, _ in
            let code = (r as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                self?.message = (200..<300).contains(code)
                    ? T("Ролик открыт в YouTube на телевизоре. Управление - пультом.", "The video is open in YouTube on the TV. Use the TV remote to control it.")
                    : T("Телевизор не открыл YouTube (код \(code)).", "The TV didn't open YouTube (code \(code)).")
            }
        }.resume()
    }

    func startCurrent() {
        guard let item = current else { return }
        guard let dev = selectedDevice else {
            pendingStart = true
            message = devices.isEmpty ? T("Ищу телевизор… Файл отправится, как только он найдётся.", "Looking for a TV… The file will be sent as soon as one is found.") : T("Выберите телевизор в списке.", "Choose a TV from the list.")
            state = .idle
            return
        }
        ensureRenderer(dev)
        guard let r = renderer else { return }
        state = .loading
        position = 0; duration = 0
        sawPlaying = false; userStopped = false
        message = nil
        let token = UUID()
        loadToken = token

        prepareFile(item) { [weak self] file in
            guard let self, self.loadToken == token else { return }
            if item.file != nil && file == nil {
                self.fail(T("Не удалось подготовить файл.", "Couldn't prepare the file."))
                return
            }
            r.localAddress { [weak self] ip in
                guard let self, self.loadToken == token else { return }
                var url: URL
                var it = item
                if let f = file {
                    if it.kind == .image { it.mime = "image/jpeg" }
                    guard let ip, let u = MediaServer.shared.url(for: f, mime: it.mime, kind: it.kind, host: ip) else {
                        if self.state != .error { self.fail(T("Не удалось связаться с телевизором. Mac и телевизор должны быть в одной сети.", "Couldn't reach the TV. The Mac and the TV must be on the same network.")) }
                        return
                    }
                    url = u
                } else if let remote = item.remote {
                    url = remote
                } else { return }
                r.load(it, url: url)
            }
        }
    }

    private func prepareFile(_ item: MediaItem, _ done: @escaping (URL?) -> Void) {
        guard let f = item.file else { done(nil); return }
        guard item.kind == .image else { done(f); return }
        if let p = preparedImages[f.path], FileManager.default.fileExists(atPath: p.path) { done(p); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let out = prepareImage(f)
            DispatchQueue.main.async {
                if let out { self.preparedImages[f.path] = out }
                done(out)
            }
        }
    }

    private func ensureRenderer(_ dev: TVDevice) {
        if rendererDeviceID == dev.id, renderer != nil { return }
        renderer?.close()
        switch dev.kind {
        case .dlna: renderer = DLNARenderer(dev)
        case .cast:
            guard let ep = dev.castEndpoint else { renderer = nil; return }
            renderer = CastRenderer(ep)
        }
        renderer?.onStatus = { [weak self] s in self?.handle(s) }
        rendererDeviceID = dev.id
        volume = -1
    }

    private func fail(_ text: String) {
        state = .error
        message = text
    }

    private func handle(_ s: RendererStatus) {
        if let e = s.error {
            if state == .loading || state == .playing || state == .paused { fail(e) } else { message = e }
            return
        }
        if let v = s.volume, Date() > volumeHold { volume = v }
        if let p = s.position, Date() > seekHold { position = p }
        if let d = s.duration, d > 0 { duration = d }
        guard let st = s.state else { return }
        if state == .stopped && userStopped && st != .playing { return }
        if st == .playing { sawPlaying = true; userStopped = false }
        let ended = s.finished || (st == .stopped && sawPlaying && !userStopped && current?.kind != .image)
        if ended {
            sawPlaying = false
            if index + 1 < queue.count {
                index += 1
                startCurrent()
            } else {
                state = .stopped
                position = 0
            }
            return
        }
        // Пока телевизор подгружает файл, он может коротко сообщать «остановлено».
        if state == .loading && st == .stopped && !sawPlaying { return }
        if state != .error || st == .playing { state = st }
    }

    // MARK: Управление

    func togglePlay() {
        switch state {
        case .playing: renderer?.pause(); state = .paused
        case .paused: renderer?.play(); state = .playing
        default: if current != nil { startCurrent() }
        }
    }

    func stop() {
        userStopped = true
        sawPlaying = false
        renderer?.stop()
        state = .stopped
        position = 0
    }

    func next() {
        guard index + 1 < queue.count else { return }
        index += 1
        startCurrent()
    }

    func prev() {
        guard index > 0 else { return }
        index -= 1
        startCurrent()
    }

    func seek(_ s: Double) {
        position = s
        seekHold = Date().addingTimeInterval(2.5)
        renderer?.seek(s)
    }

    func setVolume(_ v: Double) {
        volume = v
        volumeHold = Date().addingTimeInterval(2.5)
        volumeWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.renderer?.setVolume(v) }
        volumeWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: w)
    }

    private func updateActivity() {
        if isActive && activity == nil {
            // Mac не засыпает, пока телевизор берёт с него файл.
            activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                             reason: "Casting to TV")
        } else if !isActive, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }

    func chooseFiles() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = true
        p.canChooseFiles = true
        p.message = T("Выберите видео, фото, музыку или папку", "Choose videos, photos, music or a folder")
        p.prompt = T("На телевизор", "Send to TV")
        NSApp.activate(ignoringOtherApps: true)
        if p.runModal() == .OK { playFiles(p.urls) }
    }
}

// MARK: - Интерфейс

struct SeekBar: View {
    @ObservedObject var m: AppModel
    @State private var dragging = false
    @State private var value: Double = 0

    var body: some View {
        VStack(spacing: 2) {
            Slider(value: Binding(get: { dragging ? value : min(m.position, m.duration) }, set: { value = $0 }),
                   in: 0...max(m.duration, 1),
                   onEditingChanged: { editing in
                       if editing { value = m.position; dragging = true } else { dragging = false; m.seek(value) }
                   })
                .controlSize(.small)
            HStack {
                Text(fmtTime(dragging ? value : m.position))
                Spacer()
                Text(fmtTime(m.duration))
            }
            .font(.system(size: 10).monospacedDigit())
            .foregroundColor(.secondary)
        }
    }
}

struct PopoverView: View {
    @ObservedObject var m: AppModel
    @State private var link = ""
    @State private var dropHover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "tv").font(.system(size: 15, weight: .semibold))
                Text(kAppName).font(.system(size: 14, weight: .semibold))
                Spacer()
                if m.scanning { ProgressView().controlSize(.small) }
                Button { m.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain)
                    .help(T("Искать телевизоры заново", "Search for TVs again"))
                    .disabled(m.scanning)
            }

            deviceList
            dropZone

            HStack(spacing: 6) {
                TextField(T("Ссылка на видео или YouTube", "Video or YouTube link"), text: $link)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(sendLink)
                Button(T("Отправить", "Send"), action: sendLink)
                    .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if m.current != nil && m.state != .idle { nowPlaying }

            if let msg = m.message {
                Text(msg)
                    .font(.system(size: 11))
                    .foregroundColor(m.state == .error ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(spacing: 6) {
                Link(destination: kAdURL) {
                    Text(T("Реклама: Агентство Добрых Дел - маркетинг под ключ", "Ad: Dobroe.agency - full-cycle marketing"))
                        .font(.system(size: 11, weight: .medium))
                }
                HStack {
                    Link(T("Сказать спасибо", "Say thanks"), destination: kThanksURL).font(.system(size: 10))
                    Spacer()
                    Link(T("Разработано produmano.kg", "Made by produmano.kg"), destination: kDevURL).font(.system(size: 10))
                }
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    func sendLink() {
        let t = link
        m.sendLink(t)
        if m.message == nil || m.state == .loading { link = "" }
    }

    @ViewBuilder var deviceList: some View {
        if m.devices.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(m.scanning ? T("Ищу телевизоры в сети…", "Looking for TVs on the network…") : T("Телевизоры не найдены", "No TVs found"))
                    .font(.system(size: 13, weight: .semibold))
                Text(T("Mac и телевизор должны быть в одной Wi-Fi сети, телевизор включён. Если не находится, включите на нём DLNA или Chromecast: у Samsung это «Обмен контентом», у LG - «Share», у Android TV и Google TV - встроенный Chromecast.", "The Mac and the TV must be on the same Wi-Fi network, with the TV turned on. If it's not found, turn on DLNA or Chromecast on the TV: on Samsung it's «Content Sharing», on LG «Share», Android TV and Google TV have Chromecast built in."))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            VStack(spacing: 2) {
                ForEach(m.devices) { d in
                    Button { m.select(d) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: d.kind == .cast ? "tv.and.mediabox" : "tv")
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(d.name).font(.system(size: 13)).lineLimit(1)
                                Text(d.subtitle).font(.system(size: 10)).foregroundColor(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if m.selectedID == d.id {
                                Image(systemName: "checkmark.circle.fill").foregroundColor(.accentColor)
                            }
                        }
                        .padding(.vertical, 5)
                        .padding(.horizontal, 8)
                        .background(RoundedRectangle(cornerRadius: 7)
                            .fill(m.selectedID == d.id ? Color.accentColor.opacity(0.12) : Color.clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    var dropZone: some View {
        VStack(spacing: 7) {
            Image(systemName: "square.and.arrow.down.on.square")
                .font(.system(size: 22))
                .foregroundColor(dropHover ? Color.accentColor : Color.secondary)
            Text(T("Перетащите сюда видео, фото или музыку", "Drop videos, photos or music here"))
                .font(.system(size: 12))
            HStack(spacing: 8) {
                Button(T("Выбрать файлы…", "Choose files…")) { m.chooseFiles() }
                Button(T("Из буфера обмена", "From clipboard")) { m.sendClipboard() }
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(dropHover ? Color.accentColor : Color.secondary.opacity(0.4),
                              style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
        )
        .onDrop(of: [UTType.fileURL], isTargeted: $dropHover) { providers in
            let group = DispatchGroup()
            var urls: [URL] = []
            let lock = NSLock()
            for p in providers {
                group.enter()
                p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    var u: URL?
                    if let data = item as? Data { u = URL(dataRepresentation: data, relativeTo: nil) }
                    else if let url = item as? URL { u = url }
                    if let u { lock.lock(); urls.append(u); lock.unlock() }
                    group.leave()
                }
            }
            group.notify(queue: .main) { m.playFiles(urls) }
            return true
        }
    }

    var nowPlaying: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 18)).foregroundColor(.secondary).frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(m.current?.title ?? "").font(.system(size: 13, weight: .semibold)).lineLimit(2)
                    Text(statusLine)
                        .font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            if m.duration > 0 && m.current?.kind != .image { SeekBar(m: m) }
            HStack(spacing: 24) {
                ctl("backward.fill", 16, enabled: m.index > 0) { m.prev() }
                ctl(m.state == .playing ? "pause.circle.fill" : "play.circle.fill", 34, enabled: true) { m.togglePlay() }
                ctl("stop.fill", 16, enabled: m.isActive) { m.stop() }
                ctl("forward.fill", 16, enabled: m.index + 1 < m.queue.count) { m.next() }
            }
            .frame(maxWidth: .infinity)
            if m.volume >= 0 {
                HStack(spacing: 8) {
                    Image(systemName: "speaker.fill").font(.system(size: 10)).foregroundColor(.secondary)
                    Slider(value: Binding(get: { m.volume }, set: { m.setVolume($0) }), in: 0...1)
                        .controlSize(.small)
                    Image(systemName: "speaker.wave.3.fill").font(.system(size: 10)).foregroundColor(.secondary)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
    }

    var statusLine: String {
        var s = m.stateText
        if m.queue.count > 1 { s += " · \(m.index + 1) " + T("из", "of") + " \(m.queue.count)" }
        if let d = m.selectedDevice { s += " · " + d.name }
        return s
    }

    var icon: String {
        switch m.current?.kind {
        case .image: return "photo"
        case .audio: return "music.note"
        default: return "film"
        }
    }

    func ctl(_ name: String, _ size: CGFloat, enabled: Bool, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Image(systemName: name).font(.system(size: size))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .contentShape(Rectangle())
    }
}

// MARK: - Приложение

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    var statusItem: NSStatusItem?
    let popover = NSPopover()
    var bag = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.start()
        setupStatusItem()
        setupPopover()
        model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.updateIcon() } }
            .store(in: &bag)
        if !UserDefaults.standard.bool(forKey: "launchedBefore") {
            UserDefaults.standard.set(true, forKey: "launchedBefore")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.showPopover() }
        }
    }

    /// Файлы, открытые через Finder: «Открыть в программе → На телевизор» или перетаскивание на значок.
    func application(_ application: NSApplication, open urls: [URL]) {
        model.playFiles(urls)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.showPopover() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPopover()
        return false
    }

    func setupStatusItem() {
        let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let b = si.button {
            b.target = self
            b.action = #selector(statusClicked(_:))
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = si
        updateIcon()
    }

    func updateIcon() {
        guard let b = statusItem?.button else { return }
        let name = model.state == .playing ? "tv.fill" : "tv"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: kAppName)
        img?.isTemplate = true
        b.image = img
        b.toolTip = model.current.map { "\(kAppName): \($0.title)" } ?? kAppName
    }

    @objc func statusClicked(_ sender: NSStatusBarButton) {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true {
            popover.performClose(nil)
            statusItem?.menu = buildMenu()
            statusItem?.button?.performClick(nil)
            statusItem?.menu = nil
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover()
        }
    }

    func setupPopover() {
        let host = NSHostingController(rootView: PopoverView(m: model))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .transient
        popover.animates = true
    }

    func showPopover() {
        guard let b = statusItem?.button, !popover.isShown else { return }
        if model.devices.isEmpty { model.refresh() }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func buildMenu() -> NSMenu {
        let m = NSMenu()
        if model.devices.isEmpty {
            let i = NSMenuItem(title: model.scanning ? T("Ищу телевизоры…", "Looking for TVs…") : T("Телевизоры не найдены", "No TVs found"), action: nil, keyEquivalent: "")
            i.isEnabled = false
            m.addItem(i)
        } else {
            let h = NSMenuItem(title: T("Телевизор", "TV"), action: nil, keyEquivalent: "")
            h.isEnabled = false
            m.addItem(h)
            for d in model.devices {
                let i = item(d.name, #selector(selectDevice(_:)))
                i.representedObject = d.id
                i.state = model.selectedID == d.id ? .on : .off
                m.addItem(i)
            }
        }
        m.addItem(item(T("Искать телевизоры заново", "Search for TVs again"), #selector(rescan)))
        m.addItem(.separator())
        m.addItem(item(T("Выбрать файлы…", "Choose files…"), #selector(chooseFiles)))
        m.addItem(item(T("Отправить из буфера обмена", "Send from clipboard"), #selector(fromClipboard)))
        if model.isActive {
            m.addItem(.separator())
            m.addItem(item(model.state == .playing ? T("Пауза", "Pause") : T("Продолжить", "Resume"), #selector(togglePlay)))
            m.addItem(item(T("Остановить", "Stop"), #selector(stopPlay)))
        }
        m.addItem(.separator())
        let settings = NSMenu()
        let login = item(T("Запускать при входе в систему", "Open at login"), #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        settings.addItem(login)
        settings.addItem(.separator())
        let langMenu = NSMenu()
        for (code, title) in [("auto", T("Как в системе", "System default")), ("ru", "Русский"), ("en", "English")] {
            let li = item(title, #selector(setLanguage(_:)))
            li.representedObject = code
            li.state = Lang.setting == code ? .on : .off
            langMenu.addItem(li)
        }
        let langItem = NSMenuItem(title: T("Язык / Language", "Language / Язык"), action: nil, keyEquivalent: "")
        langItem.submenu = langMenu
        settings.addItem(langItem)
        let sItem = NSMenuItem(title: T("Настройки", "Settings"), action: nil, keyEquivalent: "")
        sItem.submenu = settings
        m.addItem(sItem)
        m.addItem(.separator())
        m.addItem(item(T("Реклама: Агентство Добрых Дел", "Ad: Dobroe.agency"), #selector(openAd)))
        m.addItem(item(T("Сказать спасибо", "Say thanks"), #selector(openThanks)))
        m.addItem(item(T("Разработано produmano.kg", "Made by produmano.kg"), #selector(openDev)))
        m.addItem(item(T("Проект на GitHub", "Project on GitHub"), #selector(openRepo)))
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: T("Выход", "Quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return m
    }

    func item(_ title: String, _ sel: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        return i
    }

    @objc func selectDevice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let d = model.devices.first(where: { $0.id == id }) else { return }
        model.select(d)
    }
    @objc func rescan() { model.refresh() }
    @objc func setLanguage(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String else { return }
        UserDefaults.standard.set(code, forKey: Lang.key)
        model.message = nil
        model.objectWillChange.send()   // окно перерисуется на новом языке
        updateIcon()
    }
    @objc func chooseFiles() { model.chooseFiles() }
    @objc func fromClipboard() { model.sendClipboard(); showPopover() }
    @objc func togglePlay() { model.togglePlay() }
    @objc func stopPlay() { model.stop() }
    @objc func openAd() { NSWorkspace.shared.open(kAdURL) }
    @objc func openThanks() { NSWorkspace.shared.open(kThanksURL) }
    @objc func openDev() { NSWorkspace.shared.open(kDevURL) }
    @objc func openRepo() { NSWorkspace.shared.open(kRepoURL) }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let a = NSAlert()
            a.messageText = T("Не получилось изменить автозапуск", "Couldn't change the login item")
            a.informativeText = error.localizedDescription
            a.runModal()
        }
    }
}

// MARK: - Точка входа

@main
struct TVCastMacApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

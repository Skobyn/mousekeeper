import AppKit
import CoreImage.CIFilterBuiltins
import CryptoKit

/// Six-digit codes from an authenticator app (RFC 6238), so the owner can allow a plan when away.
/// An agent only carries the code: it cannot work one out, use one twice, or keep guessing.
@MainActor final class PhoneCodes {
    static let mostWrong = 5

    private let secret: Data
    /// The newest code used and the wrong tries since the last right one. The copy here decides, so
    /// changing the saved one while the app runs does nothing.
    private var used = 0
    private var wrong = 0
    /// Saves key and counts as one record, for the keychain. Never user defaults: any program, an
    /// agent's shell included, could reset the counts there. It may do nothing while the keychain is
    /// locked, which is normal when the owner is away: the counts here still hold, and after a restart
    /// a locked keychain gives no key at all.
    private let save: (String) -> Void

    init(seed: Data, save: @escaping (String) -> Void) {
        self.secret = seed
        self.save = save
    }

    /// Reads back a saved record. Nil when any part is missing, so a damaged one turns codes off.
    /// Codes that could have been used just before a restart are refused, in case that was not saved.
    init?(record: String, now: Date = Date(), save: @escaping (String) -> Void) {
        let parts = record.split(separator: " ")
        guard parts.count == 3, let seed = Data(base64Encoded: String(parts[0])), seed.count == 20,
              let used = Int(parts[1]), let wrong = Int(parts[2]), used >= 0, wrong >= 0 else { return nil }
        (self.secret, self.used, self.wrong, self.save) = (seed, max(used, Int(now.timeIntervalSince1970) / 30 + 1), wrong, save)
    }

    var record: String { "\(secret.base64EncodedString()) \(used) \(wrong)" }

    var isLocked: Bool { wrong >= Self.mostWrong }
    /// Only for the owner, from the menu.
    func unlock() { wrong = 0; save(record) }

    /// Accepts a current, unused code or throws. Codes one step either side allow for a slow reply or clock.
    func use(_ entered: String, now: Date = Date()) throws {
        let code = entered.filter { !$0.isWhitespace }
        guard !isLocked else { throw BrainError("Phone codes are locked after \(Self.mostWrong) wrong tries. The owner must unlock them in Mousekeeper on the Mac.") }
        guard code.count == 6, code.allSatisfy({ $0.isASCII && $0.isNumber }) else { throw BrainError("A code is six digits.") }
        let step = Int(now.timeIntervalSince1970) / 30
        guard let match = (step - 1...step + 1).first(where: { Self.code(secret, step: $0) == code }) else {
            wrong += 1
            save(record)
            throw BrainError("Wrong or expired code. Ask the owner for the current one; do not guess. After \(Self.mostWrong) wrong tries codes are locked.")
        }
        guard match > used else { throw BrainError("That code was already used. Ask the owner for the next one.") }
        (used, wrong) = (match, 0)
        save(record)
    }

    static func code(_ secret: Data, step: Int) -> String {
        let counter = withUnsafeBytes(of: UInt64(step).bigEndian) { Data($0) }
        let mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: counter, using: SymmetricKey(data: secret)))
        let at = Int(mac[19] & 15)
        let number = (UInt32(mac[at] & 127) << 24) | (UInt32(mac[at + 1]) << 16) | (UInt32(mac[at + 2]) << 8) | UInt32(mac[at + 3])
        return String(format: "%06d", number % 1_000_000)
    }

    // MARK: Setting up

    static func newSecret() -> Data { SymmetricKey(size: .init(bitCount: 160)).withUnsafeBytes { Data($0) } }

    static func base32(_ data: Data) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var out = "", bits = 0, value = 0
        for byte in data {
            value = (value << 8 | Int(byte)) & 0xFFFF
            bits += 8
            while bits >= 5 {
                bits -= 5
                out.append(letters[value >> bits & 31])
            }
        }
        if bits > 0 { out.append(letters[value << (5 - bits) & 31]) }
        return out
    }

    static func link(_ secret: Data) -> String { "otpauth://totp/Mousekeeper?secret=\(base32(secret))&issuer=Mousekeeper" }

    static func qr(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 6, y: 6)) else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }

    /// Shows the QR code until a code from the phone proves it was scanned. Nil when cancelled.
    static func setUp() -> Data? {
        let secret = newSecret()
        var problem = ""
        while true {
            let alert = NSAlert()
            alert.messageText = "Allow plans with a code from your phone"
            alert.informativeText = problem + "Scan this with an authenticator app that is only on your phone, then type the code it shows. Do not share this picture: whoever has it can make codes."
            let picture = NSImageView()
            if let image = qr(link(secret)) { picture.image = NSImage(cgImage: image, size: NSSize(width: 200, height: 200)) }
            let key = NSTextField(wrappingLabelWithString: "Or enter this key: \(base32(secret))")
            key.isSelectable = true
            key.font = .systemFont(ofSize: 11)
            let field = NSTextField()
            field.placeholderString = "Six-digit code"
            let stack = NSStackView(views: [picture, key, field])
            stack.orientation = .vertical
            stack.frame = NSRect(x: 0, y: 0, width: 260, height: 290)
            field.widthAnchor.constraint(equalToConstant: 140).isActive = true
            alert.accessoryView = stack
            alert.addButton(withTitle: "Turn On")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            alert.window.level = .modalPanel
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            let step = Int(Date().timeIntervalSince1970) / 30, entered = field.stringValue.filter { !$0.isWhitespace }
            if (step - 1...step + 1).contains(where: { code(secret, step: $0) == entered }) { return secret }
            problem = "That code did not match. Wait for the next one and try again.\n\n"
        }
    }
}

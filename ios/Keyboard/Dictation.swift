import Foundation
import os

/// Recognizes speech while it is being recorded. All decoding runs on one queue; `phone.blood` decides where to cut
/// the recording and how to join the pieces.
final class Dictation: @unchecked Sendable {
    enum Failure: Error {
        /// Free memory in megabytes when there was too little to start.
        case memory(Int)
        case model(String)
    }

    /// Measured on a Mac: the loaded model takes 60 MB, and decoding pieces of up to 12 seconds another 50 MB.
    private static let neededMB = 120

    private let queue = DispatchQueue(label: "tinyhex.dictation", qos: .userInitiated)
    // Used on `queue` only.
    private var model: OpaquePointer?
    private var pcm: [Float] = []
    private var text: [UInt8] = []
    private var session = 0
    /// The session whose audio is wanted. Changing it makes the queue skip what is left of an older one.
    private let current = OSAllocatedUnfairLock(initialState: 0)

    static var freeMB: Int { os_proc_available_memory() / 1_048_576 }

    /// Starts a new recording and loads the model if needed. Audio may be pushed right away.
    func begin(failed: @escaping @MainActor (Failure) -> Void) {
        let id = current.withLock { $0 += 1; return $0 }
        queue.async { [self] in
            session = id
            pcm.removeAll(keepingCapacity: true)
            text.removeAll()
            do { try load() } catch let failure as Failure {
                Task { @MainActor [self] in
                    // An old load error must not stop a fresh tap after cancellation.
                    if current.withLock({ $0 }) == id { failed(failure) }
                }
            } catch {}
        }
    }

    /// 16 kHz mono, 16 bits.
    func push(_ data: Data) {
        queue.async { [self] in
            guard wanted else { return }
            data.withUnsafeBytes { raw in
                for s in raw.bindMemory(to: Int16.self) { pcm.append(Float(s) / 32768) }
            }
            while wanted {
                let n = blood { pcm.withUnsafeBufferPointer { Int(thx_cut($0.baseAddress, $0.count)) } }
                if n <= 0 || n > pcm.count { break }
                decode(n, last: false)
            }
        }
    }

    func finish(done: @escaping @MainActor (String) -> Void) {
        queue.async { [self] in
            guard wanted else { return }
            decode(pcm.count, last: true)
            guard wanted else { return }
            let result = String(decoding: text, as: UTF8.self)
            Task { @MainActor in done(result) }
        }
    }

    func cancel() { current.withLock { $0 += 1 } }

    private var wanted: Bool { model != nil && session == current.withLock { $0 } }

    private func load() throws {
        if model != nil { return }
        #if !targetEnvironment(simulator)
        if Self.freeMB < Self.neededMB { throw Failure.memory(Self.freeMB) }
        #endif
        guard let asr = Bundle.main.path(forResource: "en-ru-uk", ofType: "tzf"),
              let vad = Bundle.main.path(forResource: "silero_vad", ofType: "onnx")
        else { throw Failure.model("model files are missing") }
        var error = [CChar](repeating: 0, count: 256)
        model = tinyasr_load_file(asr, vad, &error, error.count)
        if model == nil {
            throw Failure.model(String(decoding: error.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self))
        }
        // iPhones have two performance cores.
        tinyasr_set_threads(model, 2)
    }

    /// Decodes the first `n` samples and drops them from the recording. TinyASR hears one language per pass.
    private func decode(_ n: Int, last: Bool) {
        let en = pass("en", n), ru = pass("ru", n)
        pcm.removeFirst(n)
        var out = [UInt8](repeating: 0, count: text.count + en.count + ru.count + 16)
        let size = blood { Int(thx_add(text, text.count, en, en.count, ru, ru.count, last ? 1 : 0, &out, out.count)) }
        if size <= out.count { text = Array(out[..<size]) }
    }

    private func pass(_ language: String, _ n: Int) -> [UInt8] {
        // Decoded memory stays with malloc unless it is asked to give it back.
        defer { malloc_zone_pressure_relief(nil, 0) }
        guard n > 0, let file = tinyasr_file_new(model, language, 0, nil, 0) else { return [] }
        defer { tinyasr_file_free(file) }
        pcm.withUnsafeBufferPointer { tinyasr_file_push(file, $0.baseAddress, n) }
        tinyasr_file_finish(file)
        var out: [UInt8] = []
        while let words = tinyasr_file_next(file) {
            out.append(contentsOf: UnsafeRawBufferPointer(start: words, count: strlen(words)))
            out.append(UInt8(ascii: "\n"))
        }
        return out
    }

    /// The queue can move between threads, and Blood has to know each one.
    private func blood<T>(_ body: () -> T) -> T {
        _ = blood_thread_enter()
        defer { blood_thread_leave() }
        return body()
    }
}

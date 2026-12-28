// The capture page follows github.com/stephancill/ios-keyboard-dictation (MIT, (c) 2026 Stephan Cilliers).
import UIKit
import WebKit

/// Records inside the keyboard. iOS refuses the microphone to a keyboard, but not to a web page the keyboard shows, so
/// an invisible page records and sends the sound here as 16 kHz mono 16-bit samples.
@MainActor
final class Microphone: NSObject {
    var onStarted: (() -> Void)?
    var onAudio: ((Data, Float) -> Void)?
    /// Recording ended by itself: another app took the microphone, or it could not start.
    var onFailed: ((String) -> Void)?

    private let web: WKWebView
    private var ready = false
    private var startWhenReady = false
    private var running = false
    private var heartbeat: Timer?

    override init() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        super.init()
        config.userContentController.add(Handler(self), name: "mic")
        web.uiDelegate = self
        web.navigationDelegate = self
        // Hidden or detached pages are throttled by WebKit; an almost transparent one is not.
        web.alpha = 0.01
        web.isUserInteractionEnabled = false
        web.accessibilityElementsHidden = true
    }

    func attach(to view: UIView) {
        guard web.superview !== view else { return }
        view.insertSubview(web, at: 0)
        load()
    }

    /// Never fetched: getUserMedia only needs a page with an https address.
    private func load() { web.loadHTMLString(Self.page, baseURL: URL(string: "https://tinyhex.invalid/")) }

    func start() {
        guard !running else { return }
        running = true
        #if targetEnvironment(simulator)
        startReplay()
        #else
        if ready { capture() } else { startWhenReady = true }
        #endif
    }

    /// Stops after a moment, so that the last syllable still waiting in the page's buffer arrives.
    func stop(done: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [self] in
            halt()
            done()
        }
    }

    func halt() {
        running = false
        startWhenReady = false
        heartbeat?.invalidate()
        heartbeat = nil
        web.evaluateJavaScript("stop(); 0")
    }

    private func capture() {
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.web.evaluateJavaScript("beat = performance.now(); 0") }
        }
        web.evaluateJavaScript("start(); 0")
    }

    private func fail(_ reason: String) {
        guard running else { return }
        halt()
        onFailed?(reason)
    }

    fileprivate func receive(_ body: Any) {
        guard let m = body as? [String: Any], let type = m["type"] as? String else { return }
        switch type {
        case "ready":
            ready = true
            if startWhenReady {
                startWhenReady = false
                capture()
            }
        case "started":
            if running { onStarted?() }
        case "audio":
            guard running, let s = m["data"] as? String, let data = Data(base64Encoded: s) else { return }
            onAudio?(data, (m["rms"] as? NSNumber)?.floatValue ?? 0)
        case "failed":
            fail(m["reason"] as? String ?? "unknown")
        default: break
        }
    }

    #if targetEnvironment(simulator)
    /// The simulator has no microphone for a page, so tests play a 16 kHz WAV file from the Mac instead.
    private static let wav = "/tmp/tinyhex-sim.wav"
    var hasReplay: Bool { FileManager.default.fileExists(atPath: Self.wav) }
    var onReplayed: (() -> Void)?

    private func startReplay() {
        guard let wav = FileManager.default.contents(atPath: Self.wav) else { return fail("no \(Self.wav)") }
        onStarted?()
        var at = 44
        heartbeat = Timer.scheduledTimer(withTimeInterval: 0.064, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard at < wav.count else {
                    self.heartbeat?.invalidate()
                    self.onReplayed?()
                    return
                }
                let chunk = wav.subdata(in: at..<min(at + 2048, wav.count))
                at += 2048
                let sum = chunk.withUnsafeBytes { $0.bindMemory(to: Int16.self).reduce(Float(0)) { $0 + pow(Float($1) / 32768, 2) } }
                self.onAudio?(chunk, sqrt(sum / 1024))
            }
        }
    }
    #endif

    // If the keyboard dies or freezes, `beat` stops and the page lets the microphone go within three seconds.
    private static let page = """
    <!doctype html><html><body><script>
    const post = m => webkit.messageHandlers.mic.postMessage(m);
    const encode = samples => {
      const bytes = new Uint8Array(samples.buffer, 0, samples.length * 2);
      let s = '';
      for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
      return btoa(s);
    };
    var beat = 0;
    let end = () => {};
    window.stop = () => end();
    window.start = async () => {
      end();
      let over = false, stream, context, source, node, watchdog;
      const close = () => {
        if (over) return;
        over = true;
        clearInterval(watchdog);
        if (node) { node.onaudioprocess = null; node.disconnect(); }
        source?.disconnect();
        stream?.getTracks().forEach(t => t.stop());
        context?.close().catch(() => {});
      };
      const fail = reason => { if (!over) { close(); post({ type: 'failed', reason }); } };
      end = close;
      beat = performance.now();
      try {
        try { navigator.audioSession.type = 'play-and-record'; } catch (_) {}
        stream = await navigator.mediaDevices.getUserMedia({
          audio: { channelCount: 1, echoCancellation: false, noiseSuppression: false, autoGainControl: false },
        });
        if (over) { stream.getTracks().forEach(t => t.stop()); return; }
        stream.getAudioTracks()[0].onended = () => fail('the microphone was taken away');
        // Made only now: a context can take the sound away from other apps.
        try { context = new AudioContext({ sampleRate: 16000 }); } catch (_) { context = new AudioContext(); }
        await context.resume();
        if (over) return;
        context.onstatechange = () => { if (context.state !== 'running') fail('another app interrupted the recording'); };
        watchdog = setInterval(() => { if (performance.now() - beat > 3000) fail('the keyboard stopped responding'); }, 500);
        const step = context.sampleRate / 16000;
        node = context.createScriptProcessor(context.sampleRate <= 24000 ? 1024 : 4096, 1, 1);
        let position = 0, sum = 0, count = 0;
        node.onaudioprocess = event => {
          const input = event.inputBuffer.getChannelData(0);
          const output = new Int16Array(Math.ceil(input.length / step) + 1);
          let n = 0, energy = 0;
          for (const x of input) {
            energy += x * x; sum += x; count += 1; position += 1;
            if (position >= step) {
              position -= step;
              output[n++] = Math.max(-1, Math.min(1, sum / count)) * 32767;
              sum = 0; count = 0;
            }
          }
          if (n > 0) post({ type: 'audio', data: encode(output.subarray(0, n)), rms: Math.sqrt(energy / input.length) });
        };
        source = context.createMediaStreamSource(stream);
        source.connect(node);
        node.connect(context.destination);
        post({ type: 'started' });
      } catch (e) { fail(e.name + ': ' + e.message); }
    };
    post({ type: 'ready' });
    </script></body></html>
    """
}

extension Microphone: WKUIDelegate, WKNavigationDelegate {
    // iOS still asks for the app's own microphone permission; this only skips the page's question.
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        decisionHandler(type == .microphone ? .grant : .deny)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        fail("iOS closed the recorder")
        load()
    }
}

/// WebKit keeps its handler alive, so it must not hold the microphone itself.
private final class Handler: NSObject, WKScriptMessageHandler {
    weak var mic: Microphone?
    init(_ mic: Microphone) { self.mic = mic }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) { mic?.receive(message.body) }
}

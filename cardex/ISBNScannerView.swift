import SwiftUI
import AVFoundation
import Vision
import os

private let log = Logger(subsystem: "org.elder-gods.cardex", category: "ISBNScanner")


public enum Identifier: Equatable, CustomStringConvertible {
    case isbn(String)
    case doi(String)
    case lccn(String)

    public var description: String {
        switch self {
        case .isbn(let value):
            "ISBN: \(value)"
        case .doi(let value):
            "DOI: \(value)"
        case .lccn(let value):
            "LCCN: \(value)"
        }
    }
}

public struct ISBNScannerView: View {
    @Environment(\.dismiss) private var dismiss
    let onScanned: (Identifier) -> Void

    public init(onScanned: @escaping (Identifier) -> Void) {
        self.onScanned = onScanned
    }

    public var body: some View {
        ZStack {
            CameraScannerView(onScanned: { identifier in
                onScanned(identifier)
                dismiss()
            })
            .ignoresSafeArea()

            VStack {
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }
                        .padding(12)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding()
                }
                Spacer()
                Rectangle()
                    .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8]))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 280, height: 180)
                Spacer()
                Text("Align the barcode, ISBN, LCCN, DOI or arXiv ID within the frame")
                    .padding(12)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 40)
            }
        }
        .preferredColorScheme(.dark)
        .navigationBarHidden(true)
    }
}

// MARK: - UIKit camera bridge

private struct CameraScannerView: UIViewControllerRepresentable {
    let onScanned: (Identifier) -> Void

    func makeUIViewController(context: Context) -> ScannerViewController {
        let vc = ScannerViewController()
        vc.onScanned = onScanned
        return vc
    }

    func updateUIViewController(_ uiViewController: ScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: ScannerViewController, coordinator: ()) {
        uiViewController.stopSession()
    }
}

private final class ScannerViewController: UIViewController,
        AVCaptureMetadataOutputObjectsDelegate,
        AVCaptureVideoDataOutputSampleBufferDelegate {

    var onScanned: ((Identifier) -> Void)?

    private let session = AVCaptureSession()
    private let metadataOutput = AVCaptureMetadataOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let ocrQueue = DispatchQueue(label: "org.elder-gods.cardex.ocr", qos: .default)
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didSendResult = false
    private var lastOCRTime: TimeInterval = 0

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        configureSession()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    private func configureSession() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            setupSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { if granted { self.setupSession() } }
            }
        default:
            break
        }
    }

    private func setupSession() {
        session.beginConfiguration()
        session.sessionPreset = .high

        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            return
        }
        session.addInput(input)

        guard session.canAddOutput(metadataOutput) else {
            session.commitConfiguration()
            return
        }
        session.addOutput(metadataOutput)
        metadataOutput.setMetadataObjectsDelegate(self, queue: .main)
        metadataOutput.metadataObjectTypes = [.ean13, .ean8]

        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: ocrQueue)
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
        }

        session.commitConfiguration()

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        previewLayer = layer
        previewLayer?.frame = view.bounds

        ocrQueue.async{
            self.session.startRunning()
        }
    }

    func stopSession() {
        if session.isRunning { session.stopRunning() }
    }

    // MARK: - Barcode delegate

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !didSendResult else { return }
        for obj in metadataObjects {
            guard let code = obj as? AVMetadataMachineReadableCodeObject,
                  let value = code.stringValue,
                  let isbn = normalizedISBN(from: value) else { continue }
            didSendResult = true
            stopSession()
            onScanned?(.isbn(isbn))
            return
        }
    }

    // MARK: - OCR delegate

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard !didSendResult else { return }
        let now = CACurrentMediaTime()
        guard now - lastOCRTime > 1.0 else { return }
        lastOCRTime = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let request = VNRecognizeTextRequest { [weak self] req, _ in
            guard let self, !self.didSendResult else { return }
            let strings = (req.results as? [VNRecognizedTextObservation])?.compactMap {
                $0.topCandidates(1).first?.string
            } ?? []
            if let lccn = self.findLCCN(in: strings) {
                self.didSendResult = true
                self.stopSession()
                DispatchQueue.main.async { self.onScanned?(.lccn(lccn)) }
            } else if let isbn = self.findISBN(in: strings) {
                self.didSendResult = true
                self.stopSession()
                DispatchQueue.main.async { self.onScanned?(.isbn(isbn)) }
            } else if let doi = self.findDOI(in: strings) {
                self.didSendResult = true
                self.stopSession()
                DispatchQueue.main.async { self.onScanned?(.doi(doi)) }
            } else {
                return
            }
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false

        try? VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:]).perform([request])
    }

    // MARK: - Helpers

    private func findISBN(in strings: [String]) -> String? {
        let pattern = try? NSRegularExpression(pattern: "[0-9][0-9 \\-]{8,16}[0-9Xx]")
        for text in strings {
            let nsText = text as NSString
            let range = NSRange(location: 0, length: nsText.length)
            guard let matches = pattern?.matches(in: text, range: range) else { continue }
            for match in matches {
                let candidate = nsText.substring(with: match.range)
                if let isbn = normalizedISBN(from: candidate) { return isbn }
            }
        }
        return nil
    }

    private func normalizedISBN(from raw: String) -> String? {
        let cleaned = raw.filter { $0.isNumber || $0 == "X" || $0 == "x" }
        let normalized = cleaned.uppercased()
        if normalized.count == 13, normalized.allSatisfy({ $0.isNumber }),
           normalized.hasPrefix("978") || normalized.hasPrefix("979") { return normalized }
        if normalized.count == 10 {
            let head = normalized.dropLast()
            let last = normalized.last!
            if head.allSatisfy({ $0.isNumber }), last.isNumber || last == "X" { return normalized }
        }
        return nil
    }

    private func findLCCN(in strings: [String]) -> String? {
        let pattern = try? NSRegularExpression(
            pattern: "(?i)(?:lccn|library\\s+of\\s+congress(?:[^\\n]{0,40}?(?:control|catalog|card)\\s*(?:card\\s*)?(?:number|no\\.?))?|lc\\s*(?:control|card)\\s*(?:number|no\\.?))[\\s:#.]+([a-z]{0,3}\\s*\\d{2,4}\\s*[-/]?\\s*\\d{1,6})"
        )
        for text in strings {
            let nsText = text as NSString
            let range = NSRange(location: 0, length: nsText.length)
            if let match = pattern?.firstMatch(in: text, range: range) {
                let captureRange = match.range(at: 1)
                if captureRange.location != NSNotFound {
                    let candidate = nsText.substring(with: captureRange)
                    if let lccn = normalizedLCCN(from: candidate) { return lccn }
                }
            }
        }
        return nil
    }

    private func normalizedLCCN(from raw: String) -> String? {
        var s = raw.filter { !$0.isWhitespace }
        if let slash = s.firstIndex(of: "/") {
            s = String(s[..<slash])
        }
        if let hyphen = s.firstIndex(of: "-") {
            let head = String(s[..<hyphen])
            let tail = String(s[s.index(after: hyphen)...])
            guard tail.allSatisfy({ $0.isNumber }), tail.count <= 6, !tail.isEmpty else { return nil }
            let padded = String(repeating: "0", count: 6 - tail.count) + tail
            s = head + padded
        }
        let letters = s.prefix(while: { $0.isLetter })
        let digits = s.dropFirst(letters.count)
        guard letters.count <= 3,
              digits.allSatisfy({ $0.isNumber }),
              digits.count == 8 || digits.count == 10
        else { return nil }
        return letters.lowercased() + digits
    }

    
    private func findDOI(in strings: [String]) -> String? {
        let doiPattern = try? NSRegularExpression(pattern: "(?i)(?:doi:\\s*)?(10\\.\\d{4,}/\\S+)")
        let arxivPattern = try? NSRegularExpression(pattern: "(?i)arxiv:\\s*(\\d{4}\\.\\d{4,5}(?:v\\d+)?|[a-z.-]+/\\d{7}(?:v\\d+)?)")
        for text in strings {
            let nsText = text as NSString
            let range = NSRange(location: 0, length: nsText.length)
            if let match = doiPattern?.firstMatch(in: text, range: range) {
                let captureRange = match.range(at: 1)
                if captureRange.location != NSNotFound {
                    return nsText.substring(with: captureRange)
                }
            }
            if let match = arxivPattern?.firstMatch(in: text, range: range) {
                let captureRange = match.range(at: 1)
                if captureRange.location != NSNotFound {
                    let idWithVersion = nsText.substring(with: captureRange)
                    // Strip version suffix (v1, v4, etc.) before forming DOI
                    let id = idWithVersion.replacingOccurrences(of: #"v\d+$"#, with: "", options: .regularExpression)
                    return "10.48550/arXiv.\(id)"
                }
            }
        }
        return nil
    }

}

#Preview {
    NavigationStack {
        ISBNScannerView { code in log.info("Scanned: \(code, privacy: .public)") }
    }
}

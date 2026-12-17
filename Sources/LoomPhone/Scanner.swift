import AVFoundation
import SwiftUI
import UIKit

/// The camera, looking for a QR code. It reports each code it reads; the camera stops while the view is gone.
struct Scanner: UIViewRepresentable {
    let found: (String) -> Void

    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        view.found = found
        view.start()
        return view
    }

    func updateUIView(_ view: Preview, context: Context) { view.found = found }

    static func dismantleUIView(_ view: Preview, coordinator: ()) { view.stop() }

    final class Preview: UIView, AVCaptureMetadataOutputObjectsDelegate {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var found: ((String) -> Void)?
        private let session = AVCaptureSession()

        func start() {
            backgroundColor = UIColor(white: 0.11, alpha: 1)
            guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera),
                  session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            let layer = self.layer as! AVCaptureVideoPreviewLayer
            layer.session = session
            layer.videoGravity = .resizeAspectFill
            let session = session
            DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
        }

        func stop() {
            let session = session
            DispatchQueue.global(qos: .userInitiated).async { session.stopRunning() }
        }

        nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard let code = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
            MainActor.assumeIsolated { found?(code) }
        }
    }
}

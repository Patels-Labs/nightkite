// SPDX-License-Identifier: Apache-2.0
@preconcurrency import AVFoundation  // AVCaptureSession is used from its own queue, as Apple's samples do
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
            guard let camera = Self.camera(), let input = try? AVCaptureDeviceInput(device: camera),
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

        /// The back camera that can focus up close: a multi-lens camera switches to the ultra-wide lens for a nearby
        /// code, as the Camera app does. It starts zoomed to the main lens, so the picture looks like 1x.
        private static func camera() -> AVCaptureDevice? {
            let found = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInWideAngleCamera],
                mediaType: .video, position: .back
            ).devices.first ?? AVCaptureDevice.default(for: .video)
            guard let camera = found, (try? camera.lockForConfiguration()) != nil else { return found }
            if let main = camera.virtualDeviceSwitchOverVideoZoomFactors.first {
                camera.videoZoomFactor = CGFloat(truncating: main)
            }
            if camera.isFocusModeSupported(.continuousAutoFocus) { camera.focusMode = .continuousAutoFocus }
            if camera.isAutoFocusRangeRestrictionSupported { camera.autoFocusRangeRestriction = .near }
            camera.unlockForConfiguration()
            return camera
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

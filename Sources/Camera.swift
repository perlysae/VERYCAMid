import AVFoundation
import CoreImage
import Photos
import UIKit
import VideoToolbox

final class Camera: NSObject, ObservableObject, AVCaptureDataOutputSynchronizerDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, AVCaptureMetadataOutputObjectsDelegate {
    @Published var status = "Loading..."
    @Published var recording = false
    @Published var zoom = 1.0
    @Published var blur = 14.0
    @Published var exposure = 0.0 { didSet { let v = Float(exposure); tune { $0.setExposureTargetBias(max($0.minExposureTargetBias, min(v, $0.maxExposureTargetBias)), completionHandler: nil) } } }
    @Published var torch = false { didSet { let on = torch; tune { if $0.hasTorch { $0.torchMode = on ? .on : .off } } } }
    @Published var hdr = UserDefaults.standard.bool(forKey: "hdr") {
        didSet { let on = hdr; UserDefaults.standard.set(on, forKey: "hdr"); queue.async { self.hdrOn = on } }
    }
    private var hdrOn = UserDefaults.standard.bool(forKey: "hdr")
    private var hdrPool: CVPixelBufferPool?
    private var recordingHDR = false
    private let hdrSpace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)!
    @Published var locked = false
    @Published var thumbnail: UIImage?
    @Published var recordStart = Date()
    private var focusLocked = false
    private var lastMask: CIImage?
    private var lastTap = Date.distantPast
    private let faces = AVCaptureMetadataOutput()
    private var device: AVCaptureDevice?
    private var point = CGPoint(x: 0.5, y: 0.5)

    private func tune(_ change: @escaping (AVCaptureDevice) -> Void) {
        queue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            change(d); d.unlockForConfiguration()
        }
    }

    private func apply(lock: Bool) {
        focusLocked = lock
        tune { d in
            let f: AVCaptureDevice.FocusMode = lock ? .locked : .continuousAutoFocus
            let e: AVCaptureDevice.ExposureMode = lock ? .locked : .continuousAutoExposure
            if d.isFocusModeSupported(f) { d.focusMode = f }
            if d.isExposureModeSupported(e) { d.exposureMode = e }
        }
    }

    func toggleLock() {
        locked.toggle()
        let on = locked
        queue.async { self.apply(lock: on) }
    }

    func tap(_ p: CGPoint) {
        if locked { toggleLock() }
        let z = CGFloat(zoom)
        queue.async {
            self.lastTap = Date()
            self.point = CGPoint(x: 0.5 + (p.x - 0.5) / z, y: 0.5 + (p.y - 0.5) / z)
        }
    }
    let display = AVSampleBufferDisplayLayer()

    private let session = AVCaptureSession()
    private let video = AVCaptureVideoDataOutput()
    private let depth = AVCaptureDepthDataOutput()
    private let audio = AVCaptureAudioDataOutput()
    private var sync: AVCaptureDataOutputSynchronizer?
    private let queue = DispatchQueue(label: "cam")
    private let context = CIContext(options: [.workingFormat: CIFormat.RGBAh])
    private var pool: CVPixelBufferPool?
    private var writer: AVAssetWriter?
    private var vIn: AVAssetWriterInput?
    private var aIn: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var wantRecord = false
    private var focus: Float = 1
    private var smoothZoom: CGFloat = 1

    func start() {
        UIApplication.shared.isIdleTimerDisabled = true
        AVCaptureDevice.requestAccess(for: .video) { ok in
            guard ok else { self.say("Camera access denied"); return }
            AVCaptureDevice.requestAccess(for: .audio) { _ in self.queue.async { self.configure() } }
        }
    }

    private func say(_ s: String) { DispatchQueue.main.async { self.status = s } }

    private func configure() {
        // iPhone 11/12: wide + ultrawide. 7+/8+/X/XS: wide + tele
        guard let device = AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInDualCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else {
            say("This iPhone needs two rear cameras"); return
        }
        self.device = device
        session.beginConfiguration()
        session.sessionPreset = .inputPriority
        session.addInput(input)
        if let mic = AVCaptureDevice.default(for: .audio), let m = try? AVCaptureDeviceInput(device: mic), session.canAddInput(m) {
            session.addInput(m)
        }
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        session.addOutput(video)
        session.addOutput(depth)
        if session.canAddOutput(audio) { session.addOutput(audio) }

        if session.canAddOutput(faces) { session.addOutput(faces) }
        let formats = device.formats.filter {
            let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
            return d.width <= 1920 && !$0.supportedDepthDataFormats.isEmpty
                && $0.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 30 }
        }
        let width = { (f: AVCaptureDevice.Format) in CMVideoFormatDescriptionGetDimensions(f.formatDescription).width }
        guard let format = formats.max(by: { width($0) < width($1) }),
              (try? device.lockForConfiguration()) != nil else {
            session.commitConfiguration(); say("No depth format available"); return
        }
        device.activeFormat = format
        device.activeDepthDataFormat = format.supportedDepthDataFormats.last {
            CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DisparityFloat16
        } ?? format.supportedDepthDataFormats.last
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
        device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
        device.videoZoomFactor = format.videoMinZoomFactorForDepthDataDelivery
        device.unlockForConfiguration()

        for c in [video.connection(with: .video), depth.connection(with: .depthData)] {
            c?.videoOrientation = .portrait
        }
        if let c = video.connection(with: .video), c.isVideoStabilizationSupported {
            c.preferredVideoStabilizationMode = .standard
        }
        depth.isFilteringEnabled = true
        if faces.availableMetadataObjectTypes.contains(.face) {
            faces.metadataObjectTypes = [.face]
            faces.setMetadataObjectsDelegate(self, queue: queue)
        }
        session.commitConfiguration()

        sync = AVCaptureDataOutputSynchronizer(dataOutputs: [video, depth])
        sync?.setDelegate(self, queue: queue)
        audio.setSampleBufferDelegate(self, queue: queue)
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: 1080, kCVPixelBufferHeightKey: 1920,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ] as CFDictionary, &pool)
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferWidthKey: 1080, kCVPixelBufferHeightKey: 1920,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ] as CFDictionary, &hdrPool)
        session.startRunning()
        say("1080p 30fps · tap to focus")
    }

    func dataOutputSynchronizer(_ s: AVCaptureDataOutputSynchronizer, didOutput data: AVCaptureSynchronizedDataCollection) {
        guard let v = data.synchronizedData(for: video) as? AVCaptureSynchronizedSampleBufferData,
              !v.sampleBufferWasDropped,
              let pixels = CMSampleBufferGetImageBuffer(v.sampleBuffer), let pool = pool else { return }
        var image = CIImage(cvPixelBuffer: pixels)

        if let d = data.synchronizedData(for: depth) as? AVCaptureSynchronizedDepthData, !d.depthDataWasDropped {
            let map = d.depthData.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32).depthDataMap
            updateFocus(map)
            var m = CIImage(cvPixelBuffer: map, options: [.colorSpace: NSNull()])
            m = m.transformed(by: CGAffineTransform(scaleX: image.extent.width / m.extent.width,
                                                    y: image.extent.height / m.extent.height))
            // blur grows with distance from the focus plane, relative to the subject
            let k = 2.5 / CGFloat(max(focus, 0.3))
            func side(_ sign: CGFloat) -> CIImage {
                let row = CIVector(x: sign * k, y: 0, z: 0, w: 0)
                let bias = -sign * k * CGFloat(focus) - 0.2
                return m.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": row, "inputGVector": row, "inputBVector": row,
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 1)
                ]).applyingFilter("CIColorClamp")
            }
            // background (-1) and foreground (+1)
            lastMask = side(-1).applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: side(1)])
                .clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 4])
                .cropped(to: image.extent)
        }
        // reuse the last mask when a depth frame drops, so blur does not flicker
        if blur > 0.5, let mask = lastMask {
            let half = CGAffineTransform(scaleX: 0.5, y: 0.5)
            let small = image.transformed(by: half)
            let soft = small.clampedToExtent()
                .applyingFilter("CIMaskedVariableBlur", parameters: [
                    "inputMask": mask.transformed(by: half), kCIInputRadiusKey: blur])
                .cropped(to: small.extent)
                .transformed(by: half.inverted())
            let blend = mask.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 3, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 3, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 3, w: 0)]).applyingFilter("CIColorClamp")
            image = soft.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: blend]).cropped(to: image.extent)
        }

        // zoom 1x / 3x lewat crop, lalu skala ke 1080x1920
        let e = image.extent
        smoothZoom += (CGFloat(zoom) - smoothZoom) * 0.18
        let z = smoothZoom
        let crop = e.insetBy(dx: e.width * (1 - 1 / z) / 2, dy: e.height * (1 - 1 / z) / 2)
        image = image.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .clampedToExtent()
            .applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: 1920 / crop.height,
                kCIInputAspectRatioKey: (1080 / crop.width) / (1920 / crop.height)])
            .cropped(to: CGRect(x: 0, y: 0, width: 1080, height: 1920))
            .applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: 0.25])

        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let buffer = out else { return }
        context.render(image, to: buffer)
        let time = CMSampleBufferGetPresentationTimeStamp(v.sampleBuffer)
        show(buffer, time)
        record(buffer, image, time)
    }

    private func updateFocus(_ map: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return }
        let h = CVPixelBufferGetHeight(map), w = CVPixelBufferGetWidth(map)
        let y = max(0, min(h - 1, Int(point.y * CGFloat(h))))
        let x = max(0, min(w - 1, Int(point.x * CGFloat(w))))
        let stride = CVPixelBufferGetBytesPerRow(map)
        var values: [Float32] = []
        for dy in -3...3 {
            for dx in -3...3 {
                let row = base + max(0, min(h - 1, y + dy * 2)) * stride
                let v = row.assumingMemoryBound(to: Float32.self)[max(0, min(w - 1, x + dx * 2))]
                if v.isFinite { values.append(v) }
            }
        }
        if !focusLocked, !values.isEmpty { focus += (values.sorted()[values.count / 2] - focus) * 0.2 }
    }

    // auto focus on the largest face, unless the user tapped in the last 5 seconds
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !focusLocked, Date().timeIntervalSince(lastTap) > 5,
              let face = objects.map({ $0.bounds }).max(by: { $0.width * $0.height < $1.width * $1.height }) else { return }
        point = CGPoint(x: 1 - face.midY, y: face.midX)
    }

    private func show(_ buffer: CVPixelBuffer, _ time: CMTime) {
        var desc: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &desc)
        guard let d = desc else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: d, sampleTiming: &timing, sampleBufferOut: &sample)
        guard let s = sample, let list = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: true) else { return }
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        if display.status == .failed { display.flush() }
        display.enqueue(s)
    }

    func toggle() {
        recording.toggle()
        if recording { recordStart = Date() }
        let on = recording
        queue.async {
            self.wantRecord = on
            if !on { self.finish() }
        }
    }

    private func record(_ buffer: CVPixelBuffer, _ image: CIImage, _ time: CMTime) {
        guard wantRecord else { return }
        if writer == nil {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
            guard let w = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return }
            var videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1080, AVVideoHeightKey: 1920,
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 20_000_000, AVVideoExpectedSourceFrameRateKey: 30]]
            recordingHDR = false
            if hdrOn {
                var h = videoSettings
                h[AVVideoCodecKey] = AVVideoCodecType.hevc
                h[AVVideoColorPropertiesKey] = [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
                h[AVVideoCompressionPropertiesKey] = [
                    AVVideoAverageBitRateKey: 20_000_000, AVVideoExpectedSourceFrameRateKey: 30,
                    AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String] as [String: Any]
                if w.canApply(outputSettings: h, forMediaType: .video) { videoSettings = h; recordingHDR = true }
                else { say("HDR10 not supported, recording SDR") }
            }
            let vi = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000])
            vi.expectsMediaDataInRealTime = true
            ai.expectsMediaDataInRealTime = true
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vi, sourcePixelBufferAttributes: nil)
            w.add(vi); w.add(ai)
            w.startWriting(); w.startSession(atSourceTime: time)
            writer = w; vIn = vi; aIn = ai
        }
        guard vIn?.isReadyForMoreMediaData == true else { return }
        if !recordingHDR { adaptor?.append(buffer, withPresentationTime: time); return }
        var out: CVPixelBuffer?
        if let p = hdrPool { CVPixelBufferPoolCreatePixelBuffer(nil, p, &out) }
        guard let target = out else { return }
        // lift highlights only (linear light), midtones stay close to SDR
        let curve = CIVector(x: 0, y: 1, z: 0, w: 1.5)
        let bright = image.applyingFilter("CIColorPolynomial", parameters: [
            "inputRedCoefficients": curve, "inputGreenCoefficients": curve, "inputBlueCoefficients": curve])
        context.render(bright, to: target, bounds: bright.extent, colorSpace: hdrSpace)
        adaptor?.append(target, withPresentationTime: time)
    }

    func captureOutput(_ o: AVCaptureOutput, didOutput sample: CMSampleBuffer, from c: AVCaptureConnection) {
        if wantRecord, writer != nil, aIn?.isReadyForMoreMediaData == true { aIn?.append(sample) }
    }

    private func finish() {
        guard let w = writer else { return }
        writer = nil
        vIn?.markAsFinished(); aIn?.markAsFinished()
        w.finishWriting {
            let generator = AVAssetImageGenerator(asset: AVAsset(url: w.outputURL))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 200, height: 200)
            if let frame = try? generator.copyCGImage(at: .zero, actualTime: nil) {
                DispatchQueue.main.async { self.thumbnail = UIImage(cgImage: frame) }
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: w.outputURL)
            }) { ok, _ in self.say(ok ? "Video saved to Photos" : "Save failed") }
        }
    }
}

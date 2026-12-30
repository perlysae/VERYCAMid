import AVFoundation
import CoreImage
import Photos
import UIKit
import VideoToolbox
import Vision
import Photos

final class Camera: NSObject, ObservableObject, AVCaptureDataOutputSynchronizerDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureMetadataOutputObjectsDelegate {
    @Published var status = "Loading..."
    @Published var recording = false
    @Published var zoom = 1.0
    @Published var blur = 14.0 { didSet { let v = blur; queue.async { self.setAperture(v) } } }
    private var native = false   // Apple's own Cinematic engine (iOS 26+, iPhone 13+)
    private var input: AVCaptureDeviceInput?
    @Published var exposure = 0.0 { didSet { let v = Float(exposure); tune { $0.setExposureTargetBias(max($0.minExposureTargetBias, min(v, $0.maxExposureTargetBias)), completionHandler: nil) } } }
    @Published var torch = false { didSet { let on = torch; tune { if $0.hasTorch { $0.torchMode = on ? .on : .off } } } }
    // 0 off, 1 HDR10, 2 Dolby Vision
    @Published var hdr = UserDefaults.standard.integer(forKey: "hdrMode") {
        didSet { let v = hdr; UserDefaults.standard.set(v, forKey: "hdrMode"); queue.async { self.hdrMode = v } }
    }
    @Published var classic = UserDefaults.standard.bool(forKey: "43") {
        didSet { let v = classic; UserDefaults.standard.set(v, forKey: "43"); queue.async { self.outH = v ? 1440 : 1920 } }
    }
    @Published var style = "Standard" { didSet { let v = style; queue.async { self.look = v } } }
    static let styles = ["Standard", "Natural", "Luminous", "Vibrant", "Dramatic", "Quiet", "Amber", "Gold", "Rose Gold", "Cool Rose", "Cozy", "Ethereal", "B&W"]
    // style pad: x = color (cool to warm), y = tone (deep to bright), amount = strength
    @Published var pad = CGPoint.zero { didSet { let v = pad; queue.async { self.padV = v } } }
    @Published var amount = 1.0 { didSet { let v = amount; queue.async { self.amountV = v } } }
    private var padV = CGPoint.zero
    private var amountV = 1.0
    @Published var tone = "Standard" { didSet { let v = tone; queue.async { self.toneV = v } } }
    private var toneV = "Standard"
    // 0 = auto, otherwise kelvin
    @Published var kelvin: Float = 0 { didSet { let k = kelvin; queue.async { self.setWB(k) } } }
    private func setWB(_ k: Float) {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        if k == 0 || !d.isWhiteBalanceModeSupported(.locked) {
            if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            return
        }
        var g = d.deviceWhiteBalanceGains(for: .init(temperature: k, tint: 0))
        let top = d.maxWhiteBalanceGain
        g.redGain = max(1, min(top, g.redGain)); g.greenGain = max(1, min(top, g.greenGain)); g.blueGain = max(1, min(top, g.blueGain))
        d.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
    }
    @Published var portrait = false {
        didSet { let p = portrait, c = classic; queue.async { self.portraitOn = p; self.outH = c ? 1440 : 1920 } }
    }
    @Published var light = "Natural" { didSet { let v = light; queue.async { self.lightV = v } } }
    static let lights = ["Natural", "Studio", "Contour", "Stage", "Mono"]
    private var portraitOn = false
    private var lightV = "Natural"
    private var wantPhoto = false

    func snap() { queue.async { self.wantPhoto = true } }

    private func savePhoto(_ image: CIImage) {
        guard let cg = context.createCGImage(image, from: image.extent) else { return }
        let photo = UIImage(cgImage: cg)
        DispatchQueue.main.async { self.thumbnail = photo }
        PHPhotoLibrary.shared().performChanges({ _ = PHAssetChangeRequest.creationRequestForAsset(from: photo) }) { ok, _ in
            self.say(ok ? "Photo saved to Photos" : "Save failed")
        }
    }

    // portrait lighting, applied around the AI cutout
    private func lit(_ i: CIImage) -> CIImage {
        guard lightV != "Natural", let m = aiMask else { return i }
        let mask = m.transformed(by: CGAffineTransform(scaleX: i.extent.width / m.extent.width,
                                                       y: i.extent.height / m.extent.height))
        func mix(_ front: CIImage, _ back: CIImage) -> CIImage {
            front.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: back, kCIInputMaskImageKey: mask]).cropped(to: i.extent)
        }
        func exposed(_ ev: Double) -> CIImage { i.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev]) }
        let black = CIImage(color: CIColor.black).cropped(to: i.extent)
        switch lightV {
        case "Studio": return mix(exposed(0.45), i)
        case "Contour": return mix(i.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.2]), exposed(-0.4))
        case "Stage": return mix(i, black)
        case "Mono": return mix(i.applyingFilter("CIPhotoEffectNoir"), black)
        default: return i
        }
    }

    @Published var uhd = UserDefaults.standard.bool(forKey: "4k") {
        didSet { let v = uhd; UserDefaults.standard.set(v, forKey: "4k"); queue.async { self.uhdOn = v } }
    }
    private var uhdOn = UserDefaults.standard.bool(forKey: "4k")
    @Published var film = UserDefaults.standard.bool(forKey: "24fps") {
        didSet { let v = film; UserDefaults.standard.set(v, forKey: "24fps"); queue.async { self.filmOn = v; self.setFPS() } }
    }
    private var filmOn = UserDefaults.standard.bool(forKey: "24fps")
    private var fps: Int { filmOn && !native ? 24 : 30 }   // Apple Cinematic only runs at 30
    private func setFPS() {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        d.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        d.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        d.unlockForConfiguration()
    }
    private var depthHistory: [Float32] = []
    private var aiMask: CIImage?
    private var objectBusy = false
    private var tracked: VNDetectedObjectObservation?
    private var tracker = VNSequenceRequestHandler()
    private let aiQueue = DispatchQueue(label: "ai", qos: .userInitiated)
    private let person: VNGeneratePersonSegmentationRequest = {
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return r
    }()
    private var hdrMode = UserDefaults.standard.integer(forKey: "hdrMode")
    private var outH: CGFloat = UserDefaults.standard.bool(forKey: "43") ? 1440 : 1920
    private var look = "Standard"
    private var frac = CGSize(width: 1, height: 1)
    private var pool43: CVPixelBufferPool?
    private var hdrPool43: CVPixelBufferPool?
    private var hdrPool: CVPixelBufferPool?
    private var recordingHDR = false
    private let pqSpace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)!
    private let hlgSpace = CGColorSpace(name: CGColorSpace.itur_2100_HLG)!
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
        if native { if lock { nativeFocus(locked: true) }; return }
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
        queue.async {
            self.lastTap = Date()
            self.point = CGPoint(x: 0.5 + (p.x - 0.5) * self.frac.width, y: 0.5 + (p.y - 0.5) * self.frac.height)
            if self.native { self.nativeFocus(locked: false) }
            else {
                // Vision boxes start at the bottom left
                self.tracker = VNSequenceRequestHandler()
                self.tracked = VNDetectedObjectObservation(boundingBox:
                    CGRect(x: self.point.x - 0.08, y: 1 - self.point.y - 0.06, width: 0.16, height: 0.12)
                        .intersection(CGRect(x: 0, y: 0, width: 1, height: 1)))
            }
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
        self.input = input
        var cine: AVCaptureDevice.Format?
        if #available(iOS 26.0, *), device.deviceType == .builtInDualWideCamera {
            cine = device.formats.last {
                $0.isCinematicVideoCaptureSupported && CMVideoFormatDescriptionGetDimensions($0.formatDescription).width <= 1920
            }
        }
        native = cine != nil
        session.beginConfiguration()
        session.sessionPreset = .inputPriority
        session.addInput(input)
        if let mic = AVCaptureDevice.default(for: .audio), let m = try? AVCaptureDeviceInput(device: mic), session.canAddInput(m) {
            session.addInput(m)
        }
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        session.addOutput(video)
        if !native { session.addOutput(depth) }
        if session.canAddOutput(audio) { session.addOutput(audio) }

        if session.canAddOutput(faces) { session.addOutput(faces) }
        let formats = device.formats.filter {
            let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
            return d.width <= 1920 && !$0.supportedDepthDataFormats.isEmpty
                && $0.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 30 }
        }
        let width = { (f: AVCaptureDevice.Format) in CMVideoFormatDescriptionGetDimensions(f.formatDescription).width }
        guard let format = cine ?? formats.max(by: { width($0) < width($1) }),
              (try? device.lockForConfiguration()) != nil else {
            session.commitConfiguration(); say("No depth format available"); return
        }
        device.activeFormat = format
        if !native {
        device.activeDepthDataFormat = format.supportedDepthDataFormats.last {
            CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DisparityFloat16
        } ?? format.supportedDepthDataFormats.last
        }
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        if !native { device.videoZoomFactor = format.videoMinZoomFactorForDepthDataDelivery }
        device.unlockForConfiguration()
        if #available(iOS 26.0, *), native {
            if input.isCinematicVideoCaptureSupported {
                input.isCinematicVideoCaptureEnabled = true
                faces.metadataObjectTypes = faces.requiredMetadataObjectTypesForCinematicVideoCapture
                setAperture(14)
            } else { native = false; session.addOutput(depth) }
        }

        for c in [video.connection(with: .video), depth.connection(with: .depthData)] {
            c?.videoOrientation = .portrait
        }
        if let c = video.connection(with: .video), c.isVideoStabilizationSupported {
            c.preferredVideoStabilizationMode = .standard
        }
        depth.isFilteringEnabled = true
        if !native, faces.availableMetadataObjectTypes.contains(.face) {
            faces.metadataObjectTypes = [.face]
            faces.setMetadataObjectsDelegate(self, queue: queue)
        }
        session.commitConfiguration()

        if native {
            video.setSampleBufferDelegate(self, queue: queue)
        } else {
            sync = AVCaptureDataOutputSynchronizer(dataOutputs: [video, depth])
            sync?.setDelegate(self, queue: queue)
        }
        audio.setSampleBufferDelegate(self, queue: queue)
        func make(_ format: OSType, _ height: Int) -> CVPixelBufferPool? {
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferWidthKey: 1080, kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &p)
            return p
        }
        pool = make(kCVPixelFormatType_32BGRA, 1920); pool43 = make(kCVPixelFormatType_32BGRA, 1440)
        hdrPool = make(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, 1920)
        hdrPool43 = make(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, 1440)
        session.startRunning()
        say(native ? "Apple Cinematic · tap to focus" : "Tap to focus")
    }

    func dataOutputSynchronizer(_ s: AVCaptureDataOutputSynchronizer, didOutput data: AVCaptureSynchronizedDataCollection) {
        guard let v = data.synchronizedData(for: video) as? AVCaptureSynchronizedSampleBufferData,
              !v.sampleBufferWasDropped else { return }
        process(v.sampleBuffer, data.synchronizedData(for: depth) as? AVCaptureSynchronizedDepthData)
    }

    private func process(_ sample: CMSampleBuffer, _ depthData: AVCaptureSynchronizedDepthData?) {
        guard let pixels = CMSampleBufferGetImageBuffer(sample), let pool = outH == 1440 ? pool43 : pool else { return }
        var image = CIImage(cvPixelBuffer: pixels)
        if !native { follow(pixels) }

        if let d = depthData, !d.depthDataWasDropped {
            let map = d.depthData.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32).depthDataMap
            updateFocus(map)
            let m = cleaned(map)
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
                .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 1])
                .applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: 1])
                .cropped(to: m.extent)
        }
        // reuse the last mask when a depth frame drops, so blur does not flicker
        if !native, blur > 0.5, let low = lastMask {
            let half = CGAffineTransform(scaleX: 0.35, y: 0.35)
            let small = image.transformed(by: half)
            var mask = small.applyingFilter("CIEdgePreserveUpsampleFilter", parameters: [
                "inputSmallImage": low, "inputSpatialSigma": 3, "inputLumaSigma": 0.12]).cropped(to: small.extent)
            findAI(pixels)
            let refined = aiMask.map {
                $0.transformed(by: CGAffineTransform(scaleX: small.extent.width / $0.extent.width,
                                                     y: small.extent.height / $0.extent.height))
            }
            if let p = refined {
                // the person or object in focus stays sharp
                mask = p.applyingFilter("CIColorInvert").applyingFilter("CIMultiplyCompositing",
                    parameters: [kCIInputBackgroundImageKey: mask]).cropped(to: small.extent)
            }
            let soft = small.clampedToExtent()
                .applyingFilter("CIMaskedVariableBlur", parameters: ["inputMask": mask, kCIInputRadiusKey: blur * 0.7])
                .cropped(to: small.extent)
                .transformed(by: half.inverted())
            let blend = mask.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 4, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 4, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 4, w: 0)]).applyingFilter("CIColorClamp")
                .transformed(by: half.inverted())
            image = soft.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: blend]).cropped(to: image.extent)
        }

        // zoom 1x / 3x lewat crop, lalu skala ke 1080x1920
        let e = image.extent
        smoothZoom += (CGFloat(zoom) - smoothZoom) * 0.35
        let z = smoothZoom
        if portraitOn { image = lit(image) }
        let cw = min(e.width, e.height * 1080 / outH) / z
        let ch = cw * outH / 1080
        frac = CGSize(width: cw / e.width, height: ch / e.height)
        let crop = CGRect(x: e.midX - cw / 2, y: e.midY - ch / 2, width: cw, height: ch)
        image = styled(image.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .clampedToExtent()
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 1080 / cw]))
            .cropped(to: CGRect(x: 0, y: 0, width: 1080, height: outH))

        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let buffer = out else { return }
        context.render(image, to: buffer)
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        show(buffer, time)
        if wantPhoto { wantPhoto = false; savePhoto(image) }
        record(buffer, image, time)
    }

    // fills depth holes and smooths over time, so the blur has no random patches
    private func cleaned(_ map: CVPixelBuffer) -> CIImage {
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
        let row = CVPixelBufferGetBytesPerRow(map)
        let base = CVPixelBufferGetBaseAddress(map)!
        if depthHistory.count != w * h { depthHistory = [Float32](repeating: -1, count: w * h) }
        for y in 0..<h {
            let p = (base + y * row).assumingMemoryBound(to: Float32.self)
            var last = focus
            for x in 0..<w {
                let i = y * w + x, old = depthHistory[i]
                var v = p[x]
                if !v.isFinite || v <= 0 { v = old >= 0 ? old : last }
                else if old >= 0 { v = old + (v - old) * (abs(v - old) > 0.5 ? 0.8 : 0.35) }
                depthHistory[i] = v
                last = v
            }
        }
        let data = depthHistory.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: w * 4, size: CGSize(width: w, height: h), format: .Rf, colorSpace: nil)
            .applyingFilter("CIMedianFilter")
    }

    // AI cutout (person, or object on iOS 17+) runs beside the video, never blocking it
    private func findAI(_ pixels: CVPixelBuffer) {
        guard !objectBusy else { return }
        objectBusy = true
        let target = point
        aiQueue.async {
            func label(_ map: CVPixelBuffer) -> UInt8 {
                CVPixelBufferLockBaseAddress(map, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
                let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
                let x = max(0, min(w - 1, Int(target.x * CGFloat(w)))), y = max(0, min(h - 1, Int(target.y * CGFloat(h))))
                guard let base = CVPixelBufferGetBaseAddress(map) else { return 0 }
                return (base + y * CVPixelBufferGetBytesPerRow(map)).load(fromByteOffset: x, as: UInt8.self)
            }
            let handler = VNImageRequestHandler(cvPixelBuffer: pixels, options: [:])
            var result: CIImage?
            try? handler.perform([self.person])
            if let m = self.person.results?.first?.pixelBuffer, label(m) > 128 {
                result = CIImage(cvPixelBuffer: m, options: [.colorSpace: NSNull()])
            } else if #available(iOS 17.0, *) {
                let request = VNGenerateForegroundInstanceMaskRequest()
                if (try? handler.perform([request])) != nil, let found = request.results?.first {
                    let id = label(found.instanceMask)
                    if id > 0, let m = try? found.generateScaledMaskForImage(forInstances: IndexSet(integer: Int(id)), from: handler) {
                        result = CIImage(cvPixelBuffer: m, options: [.colorSpace: NSNull()])
                    }
                }
            }
            self.queue.async { self.aiMask = result; self.objectBusy = false }
        }
    }

    // focus stays on the tapped subject while it or the phone moves
    private func follow(_ pixels: CVPixelBuffer) {
        guard let last = tracked else { return }
        let request = VNTrackObjectRequest(detectedObjectObservation: last)
        request.trackingLevel = .fast
        try? tracker.perform([request], on: pixels)
        guard let next = request.results?.first as? VNDetectedObjectObservation, next.confidence > 0.3 else {
            tracked = nil
            return
        }
        tracked = next
        point = CGPoint(x: next.boundingBox.midX, y: 1 - next.boundingBox.midY)
    }

    private func nativeFocus(locked: Bool) {
        guard #available(iOS 26.0, *), let d = device, (try? d.lockForConfiguration()) != nil else { return }
        let p = CGPoint(x: point.y, y: 1 - point.x)
        if locked { d.setCinematicVideoFixedFocus(at: p, focusMode: .strong) }
        else { d.setCinematicVideoTrackingFocus(at: p, focusMode: .weak) }
        d.unlockForConfiguration()
    }

    // slider 0...24 maps to f-stop: more blur = smaller number
    private func setAperture(_ v: Double) {
        guard #available(iOS 26.0, *), native, let i = input, i.isCinematicVideoCaptureEnabled, let f = device?.activeFormat else { return }
        i.simulatedAperture = f.maxSimulatedAperture - Float(v / 24) * (f.maxSimulatedAperture - f.minSimulatedAperture)
    }

    private func styled(_ i: CIImage) -> CIImage {
        // red, blue, saturation, contrast, gamma
        let table: [String: (CGFloat, CGFloat, Double, Double, Double)] = [
            "Natural": (1, 1, 0.95, 1.06, 1), "Luminous": (1.02, 1, 1.08, 0.97, 0.88), "Vibrant": (1, 1, 1.3, 1.05, 0.97),
            "Dramatic": (0.98, 1.02, 0.85, 1.2, 1.1), "Quiet": (1, 1, 0.75, 0.92, 0.95), "Amber": (1.09, 0.88, 1.05, 1.02, 1),
            "Gold": (1.07, 0.92, 1.12, 1.04, 0.96), "Rose Gold": (1.07, 0.98, 1.0, 1.0, 0.96), "Cool Rose": (1.02, 1.08, 0.98, 1.02, 0.97),
            "Cozy": (1.05, 0.93, 0.9, 0.96, 0.94), "Ethereal": (0.98, 1.05, 0.85, 0.9, 0.85), "B&W": (1, 1, 0, 1.08, 1)]
        let t = table[look] ?? (1, 1, 1, 1, 1)
        let a = CGFloat(amountV)
        func mix(_ v: Double) -> Double { 1 + (v - 1) * amountV }
        let r = 1 + (t.0 - 1) * a + padV.x * 0.3, b = 1 + (t.1 - 1) * a - padV.x * 0.3
        let g = 1 - padV.y * 0.15
        let colored = i.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: r, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: g, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: b, w: 0)])
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: mix(t.2), kCIInputContrastKey: mix(t.3)])
            .applyingFilter("CIGammaAdjust", parameters: ["inputPower": mix(t.4)])
        return toned(colored)
    }

    private func toned(_ i: CIImage) -> CIImage {
        switch toneV {
        case "Smooth":
            return i.applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": 0.04, "inputSharpness": 0.2])
                .applyingFilter("CIBloom", parameters: [kCIInputRadiusKey: 6, kCIInputIntensityKey: 0.25]).cropped(to: i.extent)
        case "Halation":
            // warm glow around highlights
            return i.applyingFilter("CIBloom", parameters: [kCIInputRadiusKey: 18, kCIInputIntensityKey: 0.6])
                .applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 1.06, y: 0, z: 0, w: 0)]).cropped(to: i.extent)
        case "Film":
            return i.applyingFilter("CIPhotoEffectTransfer").applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 0.6])
        case "Grain":
            guard let noise = CIFilter(name: "CIRandomGenerator")?.outputImage else { return i }
            let shift = CGAffineTransform(translationX: CGFloat.random(in: -500...0), y: CGFloat.random(in: -500...0))
            let grain = noise.transformed(by: shift).applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 1, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 1, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0.12)])
            return grain.applyingFilter("CISourceOverCompositing", parameters: [kCIInputBackgroundImageKey: i]).cropped(to: i.extent)
        default:
            return i
        }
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
        if !focusLocked, !values.isEmpty { focus += (values.sorted()[values.count / 2] - focus) * 0.1 }
    }

    // auto focus on the largest face, unless the user tapped in the last 5 seconds
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !focusLocked, tracked == nil, Date().timeIntervalSince(lastTap) > 5,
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
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1080, AVVideoHeightKey: Int(image.extent.height),
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 20_000_000, AVVideoExpectedSourceFrameRateKey: fps]]
            if uhdOn {
                videoSettings[AVVideoWidthKey] = 2160
                videoSettings[AVVideoHeightKey] = Int(image.extent.height) * 2
                videoSettings[AVVideoCompressionPropertiesKey] = [
                    AVVideoAverageBitRateKey: 45_000_000, AVVideoExpectedSourceFrameRateKey: fps]
                if !w.canApply(outputSettings: videoSettings, forMediaType: .video) {
                    videoSettings[AVVideoCodecKey] = AVVideoCodecType.hevc
                }
            }
            recordingHDR = false
            if hdrMode > 0 {
                var h = videoSettings
                h[AVVideoCodecKey] = AVVideoCodecType.hevc
                h[AVVideoColorPropertiesKey] = [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                    AVVideoTransferFunctionKey: hdrMode == 2 ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
                h[AVVideoCompressionPropertiesKey] = [
                    AVVideoAverageBitRateKey: uhdOn ? 45_000_000 : 20_000_000, AVVideoExpectedSourceFrameRateKey: fps,
                    AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String] as [String: Any]
                if hdrMode == 2, var c = h[AVVideoCompressionPropertiesKey] as? [String: Any] {
                    // ask VideoToolbox to generate Dolby Vision 8.4 metadata
                    c[kVTCompressionPropertyKey_HDRMetadataInsertionMode as String] = kVTHDRMetadataInsertionMode_Auto as String
                    h[AVVideoCompressionPropertiesKey] = c
                }
                if w.canApply(outputSettings: h, forMediaType: .video) { videoSettings = h; recordingHDR = true }
                else { say("HDR not supported, recording SDR") }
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
        if let p = image.extent.height == 1440 ? hdrPool43 : hdrPool { CVPixelBufferPoolCreatePixelBuffer(nil, p, &out) }
        guard let target = out else { return }
        // lift highlights only (linear light), midtones stay close to SDR
        let curve = CIVector(x: 0, y: 1, z: 0, w: hdrMode == 2 ? 3 : 1.5)
        let bright = image.applyingFilter("CIColorPolynomial", parameters: [
            "inputRedCoefficients": curve, "inputGreenCoefficients": curve, "inputBlueCoefficients": curve])
        context.render(bright, to: target, bounds: bright.extent, colorSpace: hdrMode == 2 ? hlgSpace : pqSpace)
        CVBufferSetAttachment(target, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(target, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(target, kCVImageBufferTransferFunctionKey,
                              hdrMode == 2 ? kCVImageBufferTransferFunction_ITU_R_2100_HLG : kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        adaptor?.append(target, withPresentationTime: time)
    }

    func captureOutput(_ o: AVCaptureOutput, didOutput sample: CMSampleBuffer, from c: AVCaptureConnection) {
        if o === video { process(sample, nil); return }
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

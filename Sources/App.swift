import SwiftUI
import AVFoundation

@main struct VERYCAMidApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct Preview: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    let fill: Bool
    final class Host: UIView {
        override func layoutSubviews() { super.layoutSubviews(); layer.sublayers?.first?.frame = bounds }
    }
    func makeUIView(context: Context) -> Host {
        let v = Host(); v.layer.addSublayer(layer); return v
    }
    func updateUIView(_ v: Host, context: Context) { layer.videoGravity = fill ? .resizeAspectFill : .resizeAspect }
}

// Kaca: asli di iOS 26+, tiruan di iOS 15-18
struct Glass: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(LinearGradient(
                    colors: [.white.opacity(0.6), .white.opacity(0.05), .white.opacity(0.3)],
                    startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1).allowsHitTesting(false))
                .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
        }
    }
}
extension View { func glass() -> some View { modifier(Glass()) } }

struct ContentView: View {
    @StateObject private var cam = Camera()
    @State private var grid = false
    @State private var pressStart: Date?
    @State private var box: CGPoint?
    @State private var zoomStart: Double?
    @State private var settings = false
    @State private var warning = false
    @State private var menu = false
    @State private var uhdWarning = false
    @State private var dial = false
    @State private var dialStart: Double?
    @State private var timer = 0
    @State private var count = 0
    @State private var panel = 0   // 1 blur, 2 exposure, 3 styles

    private func icon(_ name: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 17, weight: .medium))
                .foregroundColor(on ? .yellow : .white).frame(width: 44, height: 44)
        }.glass()
    }
    private func tag(_ text: String, _ color: Color = .white) -> some View {
        Text(text).font(.system(size: 13, weight: .semibold)).foregroundColor(color)
            .padding(.horizontal, 14).padding(.vertical, 8).glass()
    }

    private var viewfinder: some View {
        GeometryReader { g in
            let h: CGFloat = cam.classic ? 1440 : 1920
            let k = cam.classic ? min(g.size.width / 1080, g.size.height / h) : max(g.size.width / 1080, g.size.height / h)
            let r = CGRect(x: (g.size.width - 1080 * k) / 2, y: (g.size.height - h * k) / 2, width: 1080 * k, height: h * k)
            ZStack {
                Preview(layer: cam.display, fill: !cam.classic)
                if grid {
                    Path { p in
                        for i in 1...2 {
                            let x = r.minX + r.width * CGFloat(i) / 3, y = r.minY + r.height * CGFloat(i) / 3
                            p.move(to: CGPoint(x: x, y: r.minY)); p.addLine(to: CGPoint(x: x, y: r.maxY))
                            p.move(to: CGPoint(x: r.minX, y: y)); p.addLine(to: CGPoint(x: r.maxX, y: y))
                        }
                    }.stroke(Color.white.opacity(0.35), lineWidth: 1)
                }
                Color.clear.contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { _ in if pressStart == nil { pressStart = Date() } }
                        .onEnded { v in
                            let long = Date().timeIntervalSince(pressStart ?? Date()) > 0.5
                            pressStart = nil
                            cam.tap(CGPoint(x: (v.location.x - r.minX) / r.width, y: (v.location.y - r.minY) / r.height))
                            box = v.location
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if box == v.location { box = nil } }
                            if long { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { cam.toggleLock() } }
                        })
                if let b = box {
                    Rectangle().stroke(Color.yellow, lineWidth: 1.5).frame(width: 72, height: 72)
                        .position(b).allowsHitTesting(false)
                }
            }
            .simultaneousGesture(MagnificationGesture()
                .onChanged { m in
                    if zoomStart == nil { zoomStart = cam.zoom }
                    cam.zoom = max(1, min(5, (zoomStart ?? 1) * Double(m)))
                }
                .onEnded { _ in zoomStart = nil })
        }.ignoresSafeArea()
    }

    private var stylePanel: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack { ForEach(Camera.styles, id: \.self) { n in
                    Button { cam.style = n; cam.pad = .zero; cam.amount = 1 } label: { tag(n, cam.style == n ? .yellow : .white) }
                } }
            }
            ZStack {
                RoundedRectangle(cornerRadius: 22).fill(LinearGradient(colors: [.blue.opacity(0.5), .black.opacity(0.6), .orange.opacity(0.5)], startPoint: .leading, endPoint: .trailing))
                VStack(spacing: 11) { ForEach(0..<9, id: \.self) { _ in
                    HStack(spacing: 11) { ForEach(0..<9, id: \.self) { _ in Circle().fill(Color.white.opacity(0.35)).frame(width: 3, height: 3) } }
                } }
                Circle().fill(Color.white).frame(width: 22, height: 22).offset(x: cam.pad.x * 60, y: -cam.pad.y * 60)
            }
            .frame(width: 140, height: 140).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                cam.pad = CGPoint(x: max(-1, min(1, (v.location.x - 70) / 60)), y: max(-1, min(1, (70 - v.location.y) / 60)))
            })
            HStack { Text("−"); Slider(value: $cam.amount, in: 0...1); Text("+") }
            HStack { ForEach(["Standard", "Smooth", "Halation", "Film", "Grain"], id: \.self) { n in
                Button(n) { cam.tone = n }.font(.system(size: 12, weight: .semibold))
                    .foregroundColor(cam.tone == n ? .yellow : .white).frame(maxWidth: .infinity)
            } }
            HStack { ForEach([("Auto WB", Float(0)), ("Indoor", 3200), ("Daylight", 5500), ("Cloudy", 6500)], id: \.0) { n, k in
                Button(n) { cam.kelvin = k }.font(.system(size: 12, weight: .semibold))
                    .foregroundColor(cam.kelvin == k ? .yellow : .white).frame(maxWidth: .infinity)
            } }
        }.padding(10).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28))
    }

    private func shoot() {
        if count > 0 { return }
        if timer == 0 { capture(); return }
        count = timer
        tick()
    }
    private func tick() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            count -= 1
            if count > 0 { tick() } else { capture() }
        }
    }
    private func capture() {
        cam.snap()
    }

    private var fNumber: String { String(format: "%.1f", 16 - cam.blur / 24 * 14.6) }

    private var topBar: some View {
        HStack {
            icon(cam.torch ? "bolt.fill" : "bolt.slash.fill", cam.torch) { cam.torch.toggle() }
            Spacer()
            Button { panel = panel == 1 ? 0 : 1 } label: {
                tag(cam.portrait ? "ƒ \(fNumber)" : ["HD", "HDR10", "Dolby Vision"][cam.hdr] + (cam.locked ? " · LOCK" : ""), .yellow)
            }
            Spacer()
            icon("gearshape", settings) { settings = true }
        }
    }

    private var zoomPill: some View {
        HStack(spacing: 8) {
            ForEach([1.0, 2.0, 3.0], id: \.self) { z in
                let on = cam.zoom >= z && cam.zoom < (z == 3 ? 6 : z + 1)
                Text(on ? String(format: cam.zoom == z ? "%.0f×" : "%.1f×", cam.zoom) : "\(Int(z))")
                    .font(.system(size: on ? 13 : 12, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundColor(on ? .yellow : .white)
                    .frame(width: on ? 40 : 30, height: on ? 40 : 30)
                    .background(Circle().fill(Color.black.opacity(0.4)))
                    .contentShape(Circle())
                    .onTapGesture { cam.zoom = z }
            }
        }.padding(4).frame(height: 48).glass()
    }

    private var zoomDial: some View {
        GeometryReader { g in
            Canvas { c, size in
                let r = size.width * 0.72
                let center = CGPoint(x: size.width / 2, y: r + 8)
                c.fill(Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)),
                       with: .color(.black.opacity(0.5)))
                let now = log(cam.zoom) / log(5.0)
                for i in 0...80 {
                    let z = 1 + Double(i) / 20
                    let a = (log(z) / log(5.0) - now) * 1.5
                    if abs(a) > 0.75 { continue }
                    let big = i % 20 == 0
                    func point(_ d: CGFloat) -> CGPoint {
                        CGPoint(x: center.x + CGFloat(sin(a)) * (r - d), y: center.y - CGFloat(cos(a)) * (r - d))
                    }
                    var line = Path(); line.move(to: point(6)); line.addLine(to: point(big ? 24 : 16))
                    c.stroke(line, with: .color(.white.opacity(big ? 1 : 0.45)), lineWidth: big ? 2 : 1)
                    if big { c.draw(Text("\(Int(z))").font(.system(size: 14, weight: .semibold)).foregroundColor(.white), at: point(40))
                        c.draw(Text("\(Int(z) * 26)MM").font(.system(size: 9, weight: .medium)).foregroundColor(.white.opacity(0.5)), at: point(56)) }
                }
                var mark = Path()
                mark.move(to: CGPoint(x: center.x - 5, y: 0)); mark.addLine(to: CGPoint(x: center.x + 5, y: 0))
                mark.addLine(to: CGPoint(x: center.x, y: 16)); mark.closeSubpath()
                c.fill(mark, with: .color(.yellow))
                c.draw(Text(String(format: "%.1f×", cam.zoom)).font(.system(size: 16, weight: .semibold)).foregroundColor(.yellow),
                       at: CGPoint(x: center.x, y: 66))
            }
        }.frame(height: 110).clipped()
    }

    private var zoomControl: some View {
        ZStack {
            if dial { zoomDial.transition(.opacity) } else { zoomPill }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 6)
            .onChanged { v in
                if dialStart == nil { dialStart = cam.zoom; dial = true }
                cam.zoom = max(1, min(5, (dialStart ?? 1) * pow(5, -Double(v.translation.width) / 260)))
            }
            .onEnded { _ in
                dialStart = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if dialStart == nil { dial = false } }
            })
    }

    private func item(_ name: String, _ title: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        VStack(spacing: 6) {
            icon(name, on, action)
            Text(title).font(.system(size: 11, weight: .medium))
        }.frame(maxWidth: .infinity)
    }

    private var controls: some View {
        VStack(spacing: 14) {
            HStack {
                item(cam.torch ? "bolt.fill" : "bolt.slash.fill", "FLASH", cam.torch) { cam.torch.toggle() }
                item("timer", timer == 0 ? "TIMER" : "\(timer)s", timer > 0) { timer = timer == 0 ? 3 : (timer == 3 ? 10 : 0) }
                item("plusminus", "EXPOSURE", panel == 2) { panel = 2; menu = false }
            }
            HStack {
                item("camera.filters", "FILTER", panel == 3) { panel = 3; menu = false }
                item("f.cursive", "DEPTH", panel == 1) { panel = 1; menu = false }
                item("grid", "GRID", grid) { grid.toggle() }
            }
        }.padding(16).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 30))
    }

    @ViewBuilder private var panelView: some View {
        if menu {
            controls
        } else if panel == 1 {
            HStack { Text("ƒ \(fNumber)").monospacedDigit(); Slider(value: $cam.blur, in: 0...24) }
                .padding(.horizontal, 16).padding(.vertical, 6).glass()
        } else if panel == 2 {
            HStack { Text(String(format: "%+.1f", cam.exposure)).monospacedDigit(); Slider(value: $cam.exposure, in: -2...2) }
                .padding(.horizontal, 16).padding(.vertical, 6).glass()
        } else if panel == 3 {
            stylePanel
        } else if cam.portrait {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack { ForEach(Camera.lights, id: \.self) { n in
                    Button { cam.light = n } label: { tag(n, cam.light == n ? .yellow : .white) }
                } }
            }
        } else {
            Text(cam.status).font(.system(size: 12, weight: .semibold)).shadow(radius: 3)
        }
    }

    private var shutter: some View {
        Button { if cam.portrait { shoot() } else { cam.toggle() } } label: {
            RoundedRectangle(cornerRadius: cam.recording ? 7 : 31)
                .fill(cam.portrait ? Color.white : Color.red)
                .frame(width: cam.recording ? 32 : 62, height: cam.recording ? 32 : 62)
                .frame(width: 72, height: 72)
                .overlay(Circle().stroke(Color.white.opacity(0.7), lineWidth: 4))
        }
    }

    private func mode(_ title: String, _ isPortrait: Bool) -> some View {
        Button { if !cam.recording { cam.portrait = isPortrait; panel = 0 } } label: {
            Text(title).font(.system(size: 13, weight: .semibold))
                .foregroundColor(cam.portrait == isPortrait ? .yellow : .white)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Capsule().fill(Color.white.opacity(cam.portrait == isPortrait ? 0.18 : 0)))
        }
    }

    private var bottomBar: some View {
        HStack {
            Button { if let u = URL(string: "photos-redirect://") { UIApplication.shared.open(u) } } label: {
                Group {
                    if let t = cam.thumbnail { Image(uiImage: t).resizable().scaledToFill() }
                    else { Color.white.opacity(0.15) }
                }.frame(width: 48, height: 48).clipShape(Circle())
            }
            Spacer()
            HStack(spacing: 2) { mode("CINEMATIC", false); mode("PORTRAIT", true) }.padding(4).glass()
            Spacer()
            icon(cam.locked ? "lock.fill" : "lock.open", cam.locked) { cam.toggleLock() }
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            viewfinder
            VStack(spacing: 12) {
                topBar
                if cam.recording {
                    TimelineView(.periodic(from: cam.recordStart, by: 1)) { t in
                        let n = max(0, Int(t.date.timeIntervalSince(cam.recordStart).rounded()))
                        Text(String(format: "%02d:%02d", n / 60, n % 60))
                            .monospacedDigit().padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.red).cornerRadius(5)
                    }
                }
                Spacer()
                if count > 0 { Text("\(count)").font(.system(size: 80, weight: .bold)); Spacer() }
                panelView
                zoomControl
                ZStack {
                    shutter
                    HStack {
                        Spacer()
                        icon("circle.grid.3x3.fill", menu) { menu.toggle(); panel = 0 }
                    }.padding(.horizontal, 12)
                }
                bottomBar
            }.padding(.horizontal, 16).padding(.bottom, 8)
        }
        .foregroundColor(.white).accentColor(.yellow)
        .preferredColorScheme(.dark)
        .animation(.spring(response: 0.3), value: menu)
        .animation(.easeOut(duration: 0.2), value: dial)
        .animation(.spring(response: 0.3), value: cam.zoom)
        .onAppear(perform: cam.start)
        .sheet(isPresented: $settings) { settingsView }
    }

    private var settingsView: some View {
        NavigationView {
            Form {
                Section(header: Text("HDR Options"), footer: Text("Converted from SDR, preview stays SDR. On iPhones older than 12, Dolby Vision may be saved as standard HLG HDR.")) {
                    Picker("HDR", selection: $cam.hdr) {
                        Text("Off").tag(0)
                        Text("HDR10").tag(1)
                        Text("Dolby Vision").tag(2)
                    }.pickerStyle(.segmented).disabled(cam.recording)
                }
                Section(header: Text("Cinematic resolution"), footer: Text("4K is upscaled from 1080p. Apple Cinematic always records at 30fps.")) {
                    Picker("Resolution", selection: Binding(
                        get: { (cam.uhd ? 2 : 0) + (cam.film ? 0 : 1) },
                        set: { cam.uhd = $0 >= 2; cam.film = $0 % 2 == 0 })) {
                        Text("1080p 24fps").tag(0)
                        Text("1080p 30fps").tag(1)
                        Text("4K 24fps").tag(2)
                        Text("4K 30fps").tag(3)
                    }.pickerStyle(.inline).labelsHidden().disabled(cam.recording)
                }
                .onChange(of: [cam.uhd, cam.film]) { v in if v[0] { uhdWarning = true } }
                .alert("4K warning", isPresented: $uhdWarning) {
                    Button("Use 4K anyway") {}
                    Button("Stay on 1080p", role: .cancel) { cam.uhd = false }
                } message: {
                    Text("4K \(cam.film ? "24" : "30")fps on this app is upscaled from 1080p, so it does not add real detail. It may cause stutter, heat, battery drain and much larger files.")
                }
                Section(header: Text("Aspect ratio")) {
                    Picker("Ratio", selection: $cam.classic) {
                        Text("16:9 Full").tag(false)
                        Text("4:3").tag(true)
                    }.pickerStyle(.segmented).disabled(cam.recording)
                }
                Section {
                    NavigationLink("About iPhone") {
                        List(Device.info, id: \.0) { row in
                            HStack { Text(row.0); Spacer(); Text(row.1).foregroundColor(.secondary).multilineTextAlignment(.trailing) }
                        }.navigationTitle("About iPhone")
                    }
                }
                Section { Text("VERYCAMid · by veryF28MaduraKombangan").foregroundColor(.secondary) }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { settings = false } }
            .alert("Heat warning", isPresented: $warning) {
                Button("Keep on") {}
                Button("Turn off", role: .cancel) { cam.hdr = 0 }
            } message: {
                Text("\(cam.hdr == 2 ? "Dolby Vision" : "HDR10") makes your iPhone heat up faster and drains more battery.\(cam.hdr == 2 && Device.major < 13 ? " This iPhone is older than iPhone 12, so the video may show as HLG HDR instead of Dolby Vision." : "")")
            }
            .onChange(of: cam.hdr) { v in if v > 0 { warning = true } }
        }
    }
}

enum Device {
    static var id: String {
        var u = utsname(); uname(&u)
        return withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
    static var major: Int { Int(id.dropFirst(6).prefix { $0.isNumber }) ?? 0 }
    static let models: [String: String] = [
        "9,2": "7 Plus|A10", "9,4": "7 Plus|A10", "10,2": "8 Plus|A11", "10,5": "8 Plus|A11", "10,3": "X|A11", "10,6": "X|A11",
        "11,2": "XS|A12", "11,4": "XS Max|A12", "11,6": "XS Max|A12", "12,1": "11|A13", "12,3": "11 Pro|A13", "12,5": "11 Pro Max|A13",
        "13,1": "12 mini|A14", "13,2": "12|A14", "13,3": "12 Pro|A14", "13,4": "12 Pro Max|A14",
        "14,4": "13 mini|A15", "14,5": "13|A15", "14,2": "13 Pro|A15", "14,3": "13 Pro Max|A15", "14,7": "14|A15", "14,8": "14 Plus|A15",
        "15,2": "14 Pro|A16", "15,3": "14 Pro Max|A16", "15,4": "15|A16", "15,5": "15 Plus|A16", "16,1": "15 Pro|A17 Pro", "16,2": "15 Pro Max|A17 Pro",
        "17,3": "16|A18", "17,4": "16 Plus|A18", "17,1": "16 Pro|A18 Pro", "17,2": "16 Pro Max|A18 Pro",
        "18,3": "17|A19", "18,1": "17 Pro|A19 Pro", "18,2": "17 Pro Max|A19 Pro"]
    static var info: [(String, String)] {
        let m = models[String(id.dropFirst(6))]?.split(separator: "|").map(String.init)
        let disk = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
        func gb(_ key: FileAttributeKey) -> String { "\((disk?[key] as? Int64 ?? 0) / 1_000_000_000) GB" }
        let screen = UIScreen.main
        var rows = [
            ("Model", m.map { "iPhone " + $0[0] } ?? id), ("Chip", m?[1] ?? "Unknown"),
            ("iOS", UIDevice.current.systemVersion),
            ("RAM", String(format: "%.0f GB", Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824)),
            ("Storage", gb(.systemSize)), ("Free", gb(.systemFreeSize)),
            ("Screen", "\(Int(screen.nativeBounds.width))×\(Int(screen.nativeBounds.height)), \(screen.maximumFramesPerSecond) Hz"),
            ("Audio output", AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portName).joined(separator: ", "))]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera, .builtInTrueDepthCamera], mediaType: .video, position: .unspecified)
        for c in found.devices { rows.append((c.localizedName, String(format: "ƒ/%.1f", c.lensAperture))) }
        return rows
    }
}

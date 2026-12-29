import SwiftUI
import AVFoundation

@main struct VERYCAMidApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct Preview: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    final class Host: UIView {
        override func layoutSubviews() { super.layoutSubviews(); layer.sublayers?.first?.frame = bounds }
    }
    func makeUIView(context: Context) -> Host {
        let v = Host(); layer.videoGravity = .resizeAspect; v.layer.addSublayer(layer); return v
    }
    func updateUIView(_ v: Host, context: Context) {}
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
    @State private var settings = false
    @State private var heatWarning = false
    @State private var panel = 0   // 1 = blur, 2 = exposure

    private func icon(_ name: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 17, weight: .medium))
                .foregroundColor(on ? .yellow : .white).frame(width: 42, height: 42)
        }.glass()
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 10) {
                HStack {
                    icon(cam.torch ? "bolt.fill" : "bolt.slash.fill", cam.torch) { cam.torch.toggle() }
                    Spacer()
                    Text(cam.hdr ? "HDR10 · 30" : "HD · 30").font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8).glass()
                    Spacer()
                    HStack(spacing: 8) {
                        icon("grid", grid) { grid.toggle() }
                        icon("gearshape", settings) { settings = true }
                    }
                }.padding(.horizontal, 16)

                Preview(layer: cam.display)
                .overlay(GeometryReader { g in
                    ZStack {
                        if grid {
                            Path { p in
                                for i in 1...2 {
                                    let x = g.size.width * CGFloat(i) / 3, y = g.size.height * CGFloat(i) / 3
                                    p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: g.size.height))
                                    p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: g.size.width, y: y))
                                }
                            }.stroke(Color.white.opacity(0.4), lineWidth: 1)
                        }
                        Color.clear.contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 0)
                                .onChanged { _ in if pressStart == nil { pressStart = Date() } }
                                .onEnded { v in
                                    let long = Date().timeIntervalSince(pressStart ?? Date()) > 0.5
                                    pressStart = nil
                                    cam.tap(CGPoint(x: v.location.x / g.size.width, y: v.location.y / g.size.height))
                                    if long { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { cam.toggleLock() } }
                                })
                    }
                })
                .aspectRatio(9.0 / 16.0, contentMode: .fit)
                .overlay(VStack(spacing: 6) {
                    if cam.recording {
                        TimelineView(.periodic(from: cam.recordStart, by: 1)) { t in
                            let n = max(0, Int(t.date.timeIntervalSince(cam.recordStart).rounded()))
                            Text(String(format: "%02d:%02d:%02d", n / 3600, n / 60 % 60, n % 60))
                                .monospacedDigit().padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Color.red).cornerRadius(5)
                        }
                    }
                    if cam.locked {
                        Text("AE/AF LOCK").foregroundColor(.black).padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.yellow).cornerRadius(4)
                    }
                }.font(.system(size: 13, weight: .semibold)).padding(.top, 8), alignment: .top)
                .overlay(HStack(spacing: 6) {
                    ForEach([1.0, 2.0, 3.0], id: \.self) { z in
                        Button { cam.zoom = z } label: {
                            Text(cam.zoom == z ? "\(Int(z))×" : "\(Int(z))")
                                .font(.system(size: cam.zoom == z ? 14 : 12, weight: .semibold, design: .rounded))
                                .foregroundColor(cam.zoom == z ? .yellow : .white)
                                .frame(width: cam.zoom == z ? 38 : 30, height: cam.zoom == z ? 38 : 30)
                                .background(Circle().fill(Color.black.opacity(0.4)))
                        }
                    }
                }.padding(4).glass().padding(.bottom, 10), alignment: .bottom)

                Group {
                    if panel == 1 {
                        HStack { Text("ƒ"); Slider(value: $cam.blur, in: 0...24) }
                    } else if panel == 2 {
                        HStack { Text(String(format: "%+.1f", cam.exposure)).monospacedDigit(); Slider(value: $cam.exposure, in: -2...2) }
                    } else {
                        Text(cam.status)
                    }
                }
                .font(.system(size: 13, weight: .semibold)).accentColor(.yellow)
                .frame(height: 34).padding(.horizontal, 24)

                HStack {
                    icon("f.cursive", panel == 1) { panel = panel == 1 ? 0 : 1 }
                    Spacer()
                    Text("CINEMATIC").font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.yellow).padding(.horizontal, 16).padding(.vertical, 8).glass()
                    Spacer()
                    icon("plusminus.circle", panel == 2) { panel = panel == 2 ? 0 : 2 }
                }.padding(.horizontal, 32)

                HStack {
                    Button { if let u = URL(string: "photos-redirect://") { UIApplication.shared.open(u) } } label: {
                        Group {
                            if let t = cam.thumbnail { Image(uiImage: t).resizable().scaledToFill() }
                            else { Color.white.opacity(0.15) }
                        }.frame(width: 48, height: 48).clipShape(Circle())
                    }
                    Spacer()
                    Button(action: cam.toggle) {
                        RoundedRectangle(cornerRadius: cam.recording ? 7 : 31)
                            .fill(Color.red)
                            .frame(width: cam.recording ? 32 : 62, height: cam.recording ? 32 : 62)
                            .frame(width: 72, height: 72)
                            .overlay(Circle().stroke(Color.white, lineWidth: 4))
                    }
                    Spacer()
                    icon(cam.locked ? "lock.fill" : "lock.open", cam.locked) { cam.toggleLock() }
                        .frame(width: 48, height: 48)
                }.padding(.horizontal, 28)

                Text("VERYCAMid · by veryF28MaduraKombangan").font(.system(size: 10)).foregroundColor(.gray)
            }
        }
        .foregroundColor(.white)
        .preferredColorScheme(.dark)
        .animation(.spring(response: 0.3), value: cam.zoom)
        .onAppear(perform: cam.start)
        .sheet(isPresented: $settings) {
            NavigationView {
                Form {
                    Section(footer: Text("Converts SDR to 10-bit HDR10 while recording. The preview stays SDR. Makes your iPhone heat up faster and drains more battery.")) {
                        Toggle("HDR10 video", isOn: $cam.hdr).disabled(cam.recording)
                    }
                }
                .navigationTitle("Settings")
                .toolbar { Button("Done") { settings = false } }
                .alert("Heat warning", isPresented: $heatWarning) {
                    Button("Keep on") {}
                    Button("Turn off", role: .cancel) { cam.hdr = false }
                } message: {
                    Text("HDR10 makes your iPhone heat up faster. Stop recording if it gets hot.")
                }
                .onChange(of: cam.hdr) { on in if on { heatWarning = true } }
            }
        }
    }
}

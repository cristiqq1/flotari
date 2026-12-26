import SwiftUI
import AVFoundation
import Vision

@main
struct FlotariApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

typealias Joint = VNHumanBodyPoseObservation.JointName

final class Counter: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var count = 0
    @Published var status = "Pune telefonul lateral, sa te vada de la cap pana la solduri"
    @Published var points: [Joint: CGPoint] = [:]
    @Published var frameSize = CGSize(width: 480, height: 640)

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "camera", qos: .userInitiated)
    private let request = VNDetectHumanBodyPoseRequest()
    private let voice = AVSpeechSynthesizer()
    private var configured = false

    @Published var depth = 0.0
    @Published var history: [String] = UserDefaults.standard.stringArray(forKey: "history") ?? []
    @AppStorage("goal") var goal = 20
    @AppStorage("sound") var sound = true

    // total flotari pe zi, cheie "2026-12-26"
    @Published var days: [String: Int] = (UserDefaults.standard.dictionary(forKey: "days") as? [String: Int]) ?? [:]
    var record: (key: String, value: Int)? { days.max { $0.value < $1.value } }

    static func nice(_ key: String) -> String {
        let p = key.split(separator: "-")
        return p.count == 3 ? "\(p[2]).\(p[1]).\(p[0])" : key
    }

    private func addToToday() {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        let key = String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
        let oldBest = days.filter { $0.key != key }.values.max() ?? 0
        days[key, default: 0] += 1
        UserDefaults.standard.set(days, forKey: "days")
        if oldBest > 0 && days[key] == oldBest + 1 { newRecord = true }
    }
    private var newRecord = false

    // folosite doar pe main
    private var top: Double?
    private var baseWidth = 0.0
    private var baseWrist = 0.0
    private var smooth: Double?
    private var stable = 0
    private var frames = 0
    private var down = false
    private var lowest = 9.0
    private var tilt = 0.0
    private var repStart = Date()
    private var shallow = false
    private var lastSeen = Date()

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            guard ok else {
                DispatchQueue.main.async { self.status = "Permite camera din Setari > Flotari" }
                return
            }
            self.queue.async {
                self.configure()
                self.session.startRunning()
            }
        }
    }

    private func configure() {
        guard !configured else { return }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .vga640x480
        guard let cam = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
              let input = try? AVCaptureDeviceInput(device: cam),
              session.canAddInput(input) else { return }
        session.addInput(input)
        let out = AVCaptureVideoDataOutput()
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(out) else { return }
        session.addOutput(out)
        if let c = out.connection(with: .video) {
            if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
            if c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = true
            }
        }
        configured = true
    }

    func reset() {
        if count > 0 {
            let date = Date().formatted(date: .abbreviated, time: .shortened)
            history = Array((["\(date): \(count) flotari"] + history).prefix(10))
            UserDefaults.standard.set(history, forKey: "history")
        }
        count = 0
        recalibrate()
    }

    private func recalibrate() {
        top = nil
        smooth = nil
        stable = 0
        frames = 0
        down = false
        shallow = false
        depth = 0
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
        let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        try? VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up).perform([request])

        var found: [Joint: CGPoint] = [:]
        if let body = request.results?.first, let all = try? body.recognizedPoints(.all) {
            for (name, p) in all where p.confidence > 0.3 {
                found[name] = CGPoint(x: p.location.x * size.width, y: (1 - p.location.y) * size.height)
            }
        }
        DispatchQueue.main.async {
            self.frameSize = size
            self.points = found
            self.analyze(found)
        }
    }

    // Vedere din fata: cat de sus sunt umerii fata de maini, raportat la latimea umerilor
    private func analyze(_ p: [Joint: CGPoint]) {
        let wrists = [p[.leftWrist], p[.rightWrist]].compactMap { $0 }
        guard let l = p[.leftShoulder], let r = p[.rightShoulder], !wrists.isEmpty else {
            if Date().timeIntervalSince(lastSeen) > 2 {
                recalibrate()
                status = "Arata-mi umerii si mainile"
            }
            return
        }
        lastSeen = Date()
        let width = Double(hypot(l.x - r.x, l.y - r.y))
        let wristY = Double(wrists.map { $0.y }.reduce(0, +)) / Double(wrists.count)
        let shoulderY = Double(l.y + r.y) / 2
        guard width > 40 else {
            status = "Apropie-te de telefon"
            return
        }

        // mainile trebuie sa stea pe loc (pe podea)
        if top != nil && abs(wristY - baseWrist) > baseWidth * 0.45 { recalibrate() }

        let raw = (wristY - shoulderY) / (top == nil ? width : baseWidth)
        let previous = smooth ?? raw
        let value = previous * 0.5 + raw * 0.5
        smooth = value

        guard let high = top else {
            let still = abs(value - previous) < 0.08 && abs(wristY - baseWrist) < width * 0.15
            stable = (still && value > 0.7 && value < 2.3) ? stable + 1 : 0
            baseWrist = wristY
            status = "Pune palmele jos, intinde bratele si stai nemiscat"
            if stable >= 15 {
                top = value
                baseWidth = width
                say("Gata, incepe")
            }
            return
        }

        let level = value / high
        depth = min(max((1 - level) / 0.35, 0), 1)

        if !down {
            if level < 0.8 && !shallow { shallow = true; repStart = Date() }
            frames = level < 0.65 ? frames + 1 : 0
            if frames >= 2 {
                down = true
                frames = 0
                lowest = level
                tilt = 0
            } else if shallow && level > 0.9 {
                shallow = false
                say("Mai jos")
            }
            status = "Coboara"
        } else {
            lowest = min(lowest, level)
            tilt = max(tilt, Double(abs(l.y - r.y)) / baseWidth)
            frames = level > 0.85 ? frames + 1 : 0
            if frames >= 2 {
                down = false
                shallow = false
                frames = 0
                count += 1
                addToToday()
                var tip = ""
                if count == goal { tip = "Bravo, ai atins obiectivul" }
                else if tilt > 0.22 { tip = "Tine umerii drepti" }
                else if Date().timeIntervalSince(repStart) < 0.9 { tip = "Mai incet" }
                else if lowest > 0.55 { tip = "Coboara putin mai mult" }
                else if count % 5 == 0 { tip = "Foarte bine" }
                if newRecord { tip = "Record nou!"; newRecord = false }
                say("\(count). \(tip)")
            }
            status = "Urca"
        }
    }

    private func say(_ text: String) {
        guard sound else { return }
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "ro-RO")
        voice.stopSpeaking(at: .immediate)
        voice.speak(u)
    }
}

struct CameraView: UIViewRepresentable {
    let session: AVCaptureSession
    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }
    func makeUIView(context: Context) -> Preview {
        let v = Preview()
        let layer = v.layer as! AVCaptureVideoPreviewLayer
        layer.session = session
        layer.videoGravity = .resizeAspectFill
        return v
    }
    func updateUIView(_ uiView: Preview, context: Context) {}
}

struct ContentView: View {
    @StateObject private var model = Counter()
    @State private var showHistory = false
    private let bones: [(Joint, Joint)] = [
        (.leftShoulder, .rightShoulder), (.leftShoulder, .leftElbow), (.leftElbow, .leftWrist),
        (.rightShoulder, .rightElbow), (.rightElbow, .rightWrist), (.leftShoulder, .leftHip),
        (.rightShoulder, .rightHip), (.leftHip, .rightHip), (.leftHip, .leftKnee),
        (.leftKnee, .leftAnkle), (.rightHip, .rightKnee), (.rightKnee, .rightAnkle)
    ]

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraView(session: model.session).ignoresSafeArea()
            Canvas { ctx, size in
                let f = model.frameSize
                let k = max(size.width / f.width, size.height / f.height)
                func map(_ p: CGPoint) -> CGPoint {
                    CGPoint(x: p.x * k + (size.width - f.width * k) / 2,
                            y: p.y * k + (size.height - f.height * k) / 2)
                }
                var path = Path()
                for (a, b) in bones {
                    if let p = model.points[a], let q = model.points[b] {
                        path.move(to: map(p))
                        path.addLine(to: map(q))
                    }
                }
                ctx.stroke(path, with: .color(.green), lineWidth: 4)
            }
            .ignoresSafeArea()
            VStack {
                Text("\(model.count)")
                    .font(.system(size: 130, weight: .heavy, design: .rounded))
                    .shadow(radius: 8)
                Text("din \(model.goal)").font(.title2.bold()).shadow(radius: 4)
                if let best = model.record {
                    Text("Record: \(best.value) pe \(Counter.nice(best.key))")
                        .font(.headline).shadow(radius: 4)
                }
                ProgressView(value: min(Double(model.count) / Double(model.goal), 1))
                Spacer()
                Text("Adancime").font(.caption.bold())
                ProgressView(value: model.depth)
                    .tint(model.depth >= 1 ? .green : .orange)
                    .scaleEffect(y: 3)
                Text(model.status)
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)
                    .padding()
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
                HStack {
                    Button("Termina seria") { model.reset() }
                    Menu("Obiectiv") {
                        ForEach([10, 20, 30, 50, 100], id: \.self) { n in
                            Button("\(n)") { model.goal = n; model.objectWillChange.send() }
                        }
                    }
                    Button { model.sound.toggle(); model.objectWillChange.send() } label: {
                        Image(systemName: model.sound ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    }
                    Button("Istoric") { showHistory = true }
                }
                .buttonStyle(.borderedProminent)
            }
            .foregroundStyle(.white)
            .padding()
        }
        .sheet(isPresented: $showHistory) {
            NavigationStack {
                List {
                    Section("Pe zile") {
                        ForEach(model.days.keys.sorted(by: >), id: \.self) { key in
                            HStack {
                                Text(Counter.nice(key))
                                if key == model.record?.key { Text("🏆") }
                                Spacer()
                                Text("\(model.days[key] ?? 0) flotari").bold()
                            }
                        }
                    }
                    Section("Ultimele serii") {
                        ForEach(Array(model.history.enumerated()), id: \.offset) { Text($0.element) }
                    }
                }
                .navigationTitle("Istoric")
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            model.start()
        }
    }
}

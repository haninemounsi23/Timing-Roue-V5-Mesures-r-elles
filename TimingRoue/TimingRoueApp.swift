import SwiftUI
import UIKit
import AVFoundation
import CoreImage
import QuartzCore

@main struct TimingRoueApp: App {
    var body: some Scene { WindowGroup { ContentView().preferredColorScheme(.dark) } }
}

struct CapturedFrame { let time: Double; let image: CGImage }
struct RingGeometry { let center: CGPoint; let edge: CGPoint; let green: Bool; let marks: Int }

final class OpticalMeter: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var preview: CGImage?
    @Published var status = "Autoriser la caméra."
    @Published var rpm: Double? = nil
    @Published var fps = 0.0
    @Published var recording = false
    @Published var frames: [CapturedFrame] = []
    @Published var mechanical: [Double] = UserDefaults.standard.array(forKey: "mechanicalV5") as? [Double] ?? []
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "optical.capture", qos: .userInitiated)
    private let ci = CIContext(options: [.cacheIntermediates: false])
    private var configured = false, active = false
    private var geometry: RingGeometry?
    private var speed = RingSpeed(marks: 8)
    private var lastStamp: Double?, lastUI = -Double.infinity, lastPreview = -Double.infinity
    private var frameRate = 0.0
    private var startRecord: Double?, lastRecord = -Double.infinity
    private var buffer: [CapturedFrame] = []
    private let n = 240
    private lazy var directions: [(Double,Double)] = (0..<n).map { i in let a = Double(i)*2*Double.pi/Double(n); return (cos(a),sin(a)) }
    private func message(_ s: String) { DispatchQueue.main.async { self.status = s } }
    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: queue.async { self.configure() }
        case .notDetermined: AVCaptureDevice.requestAccess(for: .video) { granted in
            if granted { self.queue.async { self.configure() } } else { self.message("Caméra refusée : vérifier Réglages.") }
        }
        default: message("Caméra refusée : vérifier Réglages.")
        }
    }
    private func configure() {
        guard !active else { return }
        if !configured {
            session.beginConfiguration(); session.sessionPreset = .vga640x480
            guard let d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back), let input = try? AVCaptureDeviceInput(device: d), session.canAddInput(input) else { session.commitConfiguration(); message("Caméra indisponible."); return }
            let output = AVCaptureVideoDataOutput()
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(output) else { session.commitConfiguration(); message("Flux indisponible."); return }
            session.addInput(input); session.addOutput(output)
            if let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
            session.commitConfiguration()
            do {
                try d.lockForConfiguration(); defer { d.unlockForConfiguration() }
                if d.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 60 && $0.maxFrameRate >= 60 }) {
                    d.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 60); d.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 60)
                }
            } catch { }
            configured = true
        }
        active = true; lastStamp = nil; frameRate = 0; speed.reset(); session.startRunning(); message("Caméra active.")
    }
    func stop() { queue.async {
        self.active = false; self.finishInternal(); self.session.stopRunning(); self.speed.reset()
        DispatchQueue.main.async { self.rpm = nil; self.preview = nil; self.fps = 0 }
    } }
    func setGeometry(_ g: RingGeometry?) { queue.async {
        self.geometry = g; self.speed = RingSpeed(marks: g?.marks ?? 8)
        DispatchQueue.main.async { self.rpm = nil }
    } }
    func beginRecording() { queue.async {
        guard self.active, self.startRecord == nil else { return }
        self.buffer = []; self.lastRecord = -Double.infinity; self.startRecord = CACurrentMediaTime()
        DispatchQueue.main.async { self.frames = []; self.recording = true }
    } }
    func finishRecording() { queue.async { self.finishInternal() } }
    private func finishInternal() {
        guard startRecord != nil else { return }
        startRecord = nil; let result = buffer; buffer = []
        DispatchQueue.main.async { self.frames = result; self.recording = false }
    }
    func saveMechanical(_ a: Int, _ b: Int) {
        guard frames.indices.contains(a), frames.indices.contains(b), b>a else { return }
        let ms = (frames[b].time-frames[a].time)*1000
        guard ms > 0, ms <= 5000 else { return }
        mechanical = Array((mechanical + [ms]).suffix(20)); UserDefaults.standard.set(mechanical, forKey: "mechanicalV5"); frames = []
    }
    func discardFrames() { frames = [] }
    func resetMechanical() { mechanical = []; UserDefaults.standard.removeObject(forKey: "mechanicalV5") }
    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard active, let pb = CMSampleBufferGetImageBuffer(sample) else { return }
        let now = CACurrentMediaTime()
        let stamp = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
        guard stamp.isFinite else { return }
        if let prev = lastStamp, stamp > prev { let f = 1/(stamp-prev); frameRate = frameRate == 0 ? f : 0.9*frameRate+0.1*f }
        lastStamp = stamp
        if let g = geometry {
            CVPixelBufferLockBaseAddress(pb,.readOnly)
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), stride = CVPixelBufferGetBytesPerRow(pb)
            let cx = Double(g.center.x)*Double(w), cy = Double(g.center.y)*Double(h)
            let radius = hypot(Double(g.edge.x-g.center.x)*Double(w),Double(g.edge.y-g.center.y)*Double(h))
            if let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self), radius > 20, cx-radius*1.05 >= 1, cy-radius*1.05 >= 1, cx+radius*1.05 < Double(w-2), cy+radius*1.05 < Double(h-2) {
                let ring = directions.map { u,v -> Double in
                    var sum = 0.0
                    for factor in [0.96,1.0,1.04] {
                        let x = Int((cx+radius*factor*u).rounded()), y = Int((cy+radius*factor*v).rounded())
                        let i = y*stride+x*4
                        let b = Double(base[i]), gr = Double(base[i+1]), r = Double(base[i+2])
                        sum += g.green ? gr-max(r,b) : 0.2126*r+0.7152*gr+0.0722*b
                    }
                    return sum/3
                }
                speed.ingest(ring,at:stamp)
            } else { speed.reset() }
            CVPixelBufferUnlockBaseAddress(pb,.readOnly)
        }
        if now-lastUI >= 0.1 {
            lastUI = now
            let r = speed.stable ? speed.rpm : nil, f = frameRate
            DispatchQueue.main.async { self.rpm = r; self.fps = f }
        }
        let image = CIImage(cvPixelBuffer: pb)
        if let start = startRecord {
            if now-start >= 6 { finishInternal() }
            else if stamp-lastRecord >= 0.025 {
                let scale = min(1,640/max(image.extent.width,image.extent.height))
                let small = image.transformed(by: CGAffineTransform(scaleX:scale,y:scale))
                if let cg = ci.createCGImage(small,from:small.extent) { buffer.append(CapturedFrame(time:stamp,image:cg)); lastRecord = stamp }
            }
        }
        if now-lastPreview >= 0.07 {
            lastPreview = now
            if let cg = ci.createCGImage(image,from:image.extent) { DispatchQueue.main.async { self.preview = cg } }
        }
    }
}

struct ContentView: View {
    @StateObject private var meter = OpticalMeter()
    @State private var tab = 0
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        TabView(selection:$tab) {
            CameraScreen(meter:meter).tabItem { Label("Rotation",systemImage:"camera") }.tag(0)
            ReactionScreen().tabItem { Label("Réaction",systemImage:"hand.tap") }.tag(1)
            MechanicalScreen(meter:meter).tabItem { Label("Mécanique",systemImage:"timer") }.tag(2)
        }
        .tint(.mint)
        .onAppear { if tab != 1 { meter.start() } }
        .onChange(of:tab) { _, value in if value == 1 { meter.stop() } else { meter.start() } }
        .onChange(of:scenePhase) { _, p in if p == .active && tab != 1 { meter.start() } else { meter.stop() } }
    }
}
struct CameraScreen: View {
    @ObservedObject var meter: OpticalMeter
    @State private var center: CGPoint?
    @State private var edge: CGPoint?
    @State private var marks = 8
    @State private var green = true
    private func update() { if let center, let edge { meter.setGeometry(RingGeometry(center:center,edge:edge,green:green,marks:marks)) } else { meter.setGeometry(nil) } }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:16) {
                    previewWithRing.frame(height:340)
                    Text(center == nil ? "Touche le centre de la roue." : edge == nil ? "Touche une marque du cercle lumineux." : "Garde la roue entière visible et le téléphone immobile.").font(.footnote).foregroundStyle(.secondary)
                    HStack {
                        VStack(alignment:.leading) { Text("Vitesse mesurée").font(.caption); Text(meter.rpm.map { String(format:"%.1f tr/min",abs($0)) } ?? "—").font(.title2.monospacedDigit().bold()) }
                        Spacer()
                        VStack(alignment:.trailing) { Text("Caméra").font(.caption); Text(String(format:"%.0f i/s",meter.fps)).font(.title3.monospacedDigit()) }
                    }.padding().background(.thinMaterial,in:RoundedRectangle(cornerRadius:14))
                    if let rpm = meter.rpm { Text(abs(rpm)<0.2 ? "Quasi immobile" : rpm>0 ? "Sens horaire" : "Sens antihoraire").foregroundStyle(.mint) }
                    else { Text("Mesure indisponible ou instable").foregroundStyle(.secondary) }
                    Stepper("Marques régulières : \(marks)",value:$marks,in:1...24).onChange(of:marks) { _,_ in update() }
                    Toggle("Contraste vert",isOn:$green).onChange(of:green) { _,_ in update() }
                    Button("Recalibrer") { center=nil; edge=nil; update() }.buttonStyle(.bordered)
                    Text(meter.status).font(.footnote)
                    Text("Mesure de vitesse uniquement. Ne distingue pas les numéros. Les reflets, le flou, les marques mal espacées et l’aliasing peuvent fausser le résultat.").font(.caption).foregroundStyle(.secondary)
                }.padding()
            }.navigationTitle("Rotation réelle")
        }
    }
    private var previewWithRing: some View {
        GeometryReader { p in
            if let img = meter.preview {
                let scale = min(p.size.width/CGFloat(img.width),p.size.height/CGFloat(img.height))
                let w = CGFloat(img.width)*scale, h = CGFloat(img.height)*scale
                ZStack {
                    Image(decorative:img,scale:1).resizable().frame(width:w,height:h)
                    if let c = center {
                        Circle().fill(.mint).frame(width:8,height:8).position(x:c.x*w,y:c.y*h)
                        if let e = edge { let r = hypot((e.x-c.x)*w,(e.y-c.y)*h); Circle().strokeBorder(.mint,style:StrokeStyle(lineWidth:1,dash:[4,4])).frame(width:r*2,height:r*2).position(x:c.x*w,y:c.y*h) }
                    }
                }.frame(width:w,height:h).clipped().contentShape(Rectangle()).gesture(SpatialTapGesture().onEnded { v in
                    let point = CGPoint(x:v.location.x/w,y:v.location.y/h)
                    guard (0...1).contains(point.x),(0...1).contains(point.y) else { return }
                    if center == nil { center=point } else { edge=point }; update()
                }).position(x:p.size.width/2,y:p.size.height/2)
            } else { ProgressView().frame(maxWidth:.infinity,maxHeight:.infinity) }
        }.background(.black).clipShape(RoundedRectangle(cornerRadius:16))
    }
}

struct ReactionScreen: View {
    @AppStorage("reactionV5") private var stored = Data()
    @State private var measures: [Double] = []
    @State private var state = 0 // 0 ready, 1 wait, 2 cue
    @State private var cue = 0.0
    @State private var task: Task<Void,Never>?
    @State private var message = "Lance le test, puis touche le bouton dès la vibration."
    @AppStorage("reactionHapticV5") private var haptic = true
    @State private var generator = UIImpactFeedbackGenerator(style:.heavy)
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:18) {
                    Text("Mesure personnelle").font(.title2.bold())
                    Text("Le délai est mesuré depuis la commande du signal jusqu’au toucher de l’écran. Il inclut donc les délais matériels et logiciels, et ne mesure pas uniquement les réflexes.").foregroundStyle(.secondary)
                    Toggle("Signal haptique (sinon visuel)",isOn:$haptic).disabled(state != 0)
                    Text(message).font(.subheadline)
                    Button(action:press) {
                        Text(state == 0 ? "Démarrer" : haptic ? "Touche dès la vibration" : state == 1 ? "Attends…" : "TOUCHE !").font(.title.bold()).frame(maxWidth:.infinity,minHeight:140)
                    }.buttonStyle(.borderedProminent).tint(state == 2 && !haptic ? .green : .indigo)
                    LabeledContent("Dernier essai",value:measures.last.map { String(format:"%.0f ms",$0) } ?? "—")
                    LabeledContent("Médiane",value:median(measures).map { String(format:"%.0f ms",$0) } ?? "—")
                    LabeledContent("Essais valides",value:"\(measures.count)")
                    Text("Effectue 5 à 10 essais avec le même type de signal. Le toucher de l’écran n’est pas identique à l’appui sur un bouton physique.").font(.caption).foregroundStyle(.secondary)
                    Button("Effacer les mesures",role:.destructive) { measures=[]; persist() }.disabled(state != 0)
                    if !measures.isEmpty { ShareLink(item: "Réaction signal-écran (ms)\n"+measures.map { String(format:"%.1f",$0) }.joined(separator:"\n")) }
                }.padding()
            }.navigationTitle("Réaction réelle")
        }.onAppear { measures = (try? JSONDecoder().decode([Double].self,from:stored)) ?? [] }
        .onChange(of:haptic) { _,_ in measures=[]; persist(); message="Type de signal modifié : nouvelle série." }
        .onDisappear { cancel() }.onChange(of:scenePhase) { _, p in if p != .active { cancel() } }
    }
    private func persist() { stored = (try? JSONEncoder().encode(measures)) ?? Data() }
    private func cancel() { task?.cancel(); task=nil; state=0 }
    private func press() {
        if state == 0 {
            state=1; message="Attends le signal sans anticiper."
            if haptic { generator.prepare() }
            task=Task { @MainActor in
                do { try await Task.sleep(nanoseconds:UInt64.random(in:1_500_000_000...3_500_000_000)) } catch { return }
                guard !Task.isCancelled,state == 1 else { return }
                cue=CACurrentMediaTime(); state=2
                if haptic { generator.impactOccurred() }
                else { message="Signal émis." }
            }
        } else if state == 1 {
            cancel(); message="Départ anticipé : essai annulé."
        } else {
            let ms=(CACurrentMediaTime()-cue)*1000
            cancel()
            if ms >= 80 && ms <= 2000 { measures=Array((measures+[ms]).suffix(100)); persist(); message=String(format:"Mesuré : %.0f ms",ms) }
            else { message="Mesure hors plage : recommence." }
        }
    }
}
struct MechanicalScreen: View {
    @ObservedObject var meter: OpticalMeter
    @State private var index=0
    @State private var first: Int?
    @State private var second: Int?
    private var measured: Double? {
        guard let a=first, let b=second, meter.frames.indices.contains(a), meter.frames.indices.contains(b), b>a else { return nil }
        return (meter.frames[b].time-meter.frames[a].time)*1000
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:14) {
                    Text("Filme simultanément le bouton physique et l’élément mobile sur le banc. Ensuite, indique les deux images de référence. La mesure est calculée à partir des horodatages de la caméra.").font(.subheadline)
                    if let image=meter.preview { Image(decorative:image,scale:1).resizable().scaledToFit().frame(maxHeight:230).clipShape(RoundedRectangle(cornerRadius:12)) }
                    Button(meter.recording ? "Terminer la capture" : "Filmer un essai (6 s max)") {
                        if meter.recording { meter.finishRecording() } else { first=nil; second=nil; index=0; meter.beginRecording() }
                    }.buttonStyle(.borderedProminent).disabled(meter.preview == nil)
                    if !meter.frames.isEmpty {
                        Divider()
                        if meter.frames.indices.contains(index) {
                            Image(decorative:meter.frames[index].image,scale:1).resizable().scaledToFit().frame(maxHeight:280)
                            Text("Image \(index+1)/\(meter.frames.count)").monospacedDigit()
                            Slider(value:Binding(get:{ Double(index) },set:{ index=Int($0.rounded()) }),in:0...Double(max(1,meter.frames.count-1)),step:1)
                            HStack { Button("−1 image") { index=max(0,index-1) }; Spacer(); Button("+1 image") { index=min(meter.frames.count-1,index+1) } }.buttonStyle(.bordered)
                            Button(first.map { "Pression : image \($0+1)" } ?? "Marquer la pression") { first=index }.buttonStyle(.bordered)
                            Button(second.map { "Arrivée : image \($0+1)" } ?? "Marquer l’arrivée") { second=index }.buttonStyle(.bordered)
                            if let ms=measured { Text(String(format:"Délai : %.0f ms",ms)).font(.title2.bold()) }
                            Button("Enregistrer la mesure") { if let a=first,let b=second { meter.saveMechanical(a,b) }; first=nil; second=nil; index=0 }.buttonStyle(.borderedProminent).disabled(!(measured.map { $0>0 && $0<=5000 } ?? false))
                        }
                        Button("Écarter cet essai",role:.destructive) { meter.discardFrames(); index=0; first=nil; second=nil }
                    }
                    Divider()
                    LabeledContent("Médiane mécanique",value:median(meter.mechanical).map { String(format:"%.0f ms",$0) } ?? "—")
                    LabeledContent("Essais",value:"\(meter.mechanical.count)")
                    Text("La capture d’étalonnage conserve environ 20 à 40 images/s selon l’appareil. L’incertitude dépend du nombre d’images entre les événements et de leur visibilité. Aucune mesure si le bouton ou l’arrivée est invisible.").font(.caption).foregroundStyle(.secondary)
                    if !meter.mechanical.isEmpty { ShareLink(item:"Délais mécaniques (ms)\n"+meter.mechanical.map { String(format:"%.1f",$0) }.joined(separator:"\n")); Button("Effacer les mesures",role:.destructive) { meter.resetMechanical() } }
                }.padding()
            }.navigationTitle("Délai mécanique")
        }
    }
}

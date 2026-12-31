import SwiftUI
import AppKit
import CoreAudio
import AudioToolbox
import Foundation
import Darwin
import Combine

func check(_ status: OSStatus, _ context: String) throws {
    if status != noErr { throw NSError(domain: "Pablo Mixer", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "\(context) (\(status))"]) }
}
func addr(_ s: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
}
func scalar<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
    var a = addr(selector), v = initial, n = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutableBytes(of: &v) { AudioObjectGetPropertyData(id, &a, 0, nil, &n, $0.baseAddress!) }
    return status == noErr ? v : nil
}
func stringProp(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var a = addr(selector), v: CFString?, n = UInt32(MemoryLayout<CFString?>.size)
    let status = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(id,&a,0,nil,&n,$0) }; guard status == noErr else { return nil }; return v as String?
}
func processObjects() -> [AudioObjectID]? {
    var a = addr(kAudioHardwarePropertyProcessObjectList), n: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),&a,0,nil,&n) == noErr else { return nil }
    guard n>0 else {return []}; var ids = [AudioObjectID](repeating:0,count:Int(n)/4)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&a,0,nil,&n,&ids) == noErr else { return nil }
    return Array(ids.prefix(Int(n)/4))
}
struct Output:Equatable {
    let id:AudioObjectID, uid:String, name:String
    static func current() -> Output? {
        guard let id = scalar(AudioObjectID(kAudioObjectSystemObject),kAudioHardwarePropertyDefaultOutputDevice,AudioObjectID(0)), id != 0,
            let uid=stringProp(id,kAudioDevicePropertyDeviceUID), let name=stringProp(id,kAudioObjectPropertyName) else {return nil}
        return Output(id:id,uid:uid,name:name)
    }
}
struct AppRow: Identifiable {
    let pid:pid_t, bundle:String, name:String, icon:NSImage?, appURL:URL?
    var audioIDs:[AudioObjectID] = [], runningOutput=false
    var id:pid_t {pid}
}
// Prefer exact PID; otherwise associate only a bundle nested in an identified running app.
func inventory() -> [AppRow]? {
    guard let objects=processObjects() else {return nil}
    let running=NSWorkspace.shared.runningApplications.filter{ app in
        guard !app.isTerminated,app.processIdentifier != getpid() else{return false}
        if app.activationPolicy == .regular{return true}
        // Include ordinary third-party menu-bar apps, not system daemons or nested helpers.
        guard app.activationPolicy == .accessory,let path=app.bundleURL?.path else{return false}
        return (path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory()+"/Applications/")) && !path.contains("/Contents/")
    }
    var rows = running.map { AppRow(pid:$0.processIdentifier,bundle:$0.bundleIdentifier ?? "",name:$0.localizedName ?? "Aplicación",icon:$0.icon,appURL:$0.bundleURL) }
    for id in objects {
        guard let pid=scalar(id,kAudioProcessPropertyPID,pid_t(0)),pid>0,pid != getpid() else {continue}
        let bundle=stringProp(id,kAudioProcessPropertyBundleID) ?? ""
        var index=rows.firstIndex{$0.pid==pid}
        if index==nil, !bundle.isEmpty {
            let exact=rows.indices.filter{!rows[$0].bundle.isEmpty && rows[$0].bundle==bundle}
            if exact.count==1 {index=exact.first}
        }
        if index==nil {
            var bytes=[CChar](repeating:0,count:4096)
            let len=proc_pidpath(pid,&bytes,UInt32(bytes.count))
            if len>0 {
                let path=String(cString:bytes)
                let matches=rows.indices.filter{ i in guard let parent=rows[i].appURL?.standardizedFileURL.path else{return false};return path.hasPrefix(parent+"/Contents/") }
                if matches.count==1 {index=matches.first}
            }
        }
        if index==nil, let url=NSRunningApplication(processIdentifier:pid)?.bundleURL?.standardizedFileURL.path {
            let matches=rows.indices.filter{ i in guard let parent=rows[i].appURL?.standardizedFileURL.path else{return false};return url.hasPrefix(parent+"/Contents/") }
            if matches.count==1 {index=matches.first}
        }
        guard let i=index else {continue}
        rows[i].audioIDs.append(id)
        rows[i].runningOutput = rows[i].runningOutput || (scalar(id,kAudioProcessPropertyIsRunningOutput,UInt32(0)) == 1)
    }
    for i in rows.indices {rows[i].audioIDs=Array(Set(rows[i].audioIDs)).sorted()}
    return rows.sorted{ a,b in let order=a.name.localizedCaseInsensitiveCompare(b.name); return order == .orderedSame ? a.pid < b.pid : order == .orderedAscending }
}

// No recording. Fixed-size stereo PCM ring, with fail-open errors and short ramp.
final class PCMBuffer: @unchecked Sendable {
    let lock=NSLock(); var data:[Float]; var readIndex=0,writeIndex=0,count=0
    var target:Float=1, gain:Float=1, failure=false, written=0, callbacks=0
    let ramp:Float
    init(rate:Double, initial:Float) { data=Array(repeating:0,count:max(512,Int(rate*0.12)*2));target=initial;gain=initial;ramp=Float(1/max(1,rate*0.008)) }
    func set(_ value:Float) {lock.lock();target=max(0,min(1,value));lock.unlock()}
    func markFailure(){lock.lock();failure=true;lock.unlock()}
    func stats()->(Bool,Int,Int){lock.lock();defer{lock.unlock()};return(failure,written,callbacks)}
    func append(_ left:UnsafePointer<Float>,_ right:UnsafePointer<Float>?,frames:Int){
        lock.lock();defer{lock.unlock()}; guard frames>0 else{return};written+=frames
        for i in 0..<frames {
            if count+2>data.count {readIndex=(readIndex+2)%data.count;count-=2}
            let l=left[right == nil ? i*2:i],r=right == nil ? left[i*2+1]:right![i]
            data[writeIndex]=l.isFinite ? l:0;data[(writeIndex+1)%data.count]=r.isFinite ? r:0
            writeIndex=(writeIndex+2)%data.count;count+=2
        }
    }
    func render(_ p:UnsafeMutablePointer<Float>,frames:Int){
        lock.lock();defer{lock.unlock()};callbacks+=1
        for i in 0..<frames {
            if gain != target {gain += max(-ramp,min(ramp,target-gain))}
            if count>=2 {p[2*i]=data[readIndex]*gain;p[2*i+1]=data[(readIndex+1)%data.count]*gain;readIndex=(readIndex+2)%data.count;count-=2}
            else {p[2*i]=0;p[2*i+1]=0}
        }
    }
}
final class Route: @unchecked Sendable {
    let ids:[AudioObjectID], output:Output
    private var tapID:AudioObjectID=0, aggregate:AudioObjectID=0, io:AudioDeviceIOProcID?, queue:AudioQueueRef?
    private var buffer:PCMBuffer?, started=false, stopped=false
    init(ids:[AudioObjectID],output:Output) {self.ids=ids;self.output=output}
    func set(_ value:Float){buffer?.set(value)}
    func health()->(Bool,Int,Int){buffer?.stats() ?? (true,0,0)}
    func start(initial:Float) throws {
        do {
            let tap=CATapDescription(stereoMixdownOfProcesses:ids)
            tap.name="Pablo Mixer · app";tap.isPrivate=true;tap.muteBehavior = .mutedWhenTapped
            try check(AudioHardwareCreateProcessTap(tap,&tapID),"Crear control de audio")
            guard let format=scalar(tapID,kAudioTapPropertyFormat,AudioStreamBasicDescription()),format.mChannelsPerFrame==2,format.mBitsPerChannel==32,format.mFormatID==kAudioFormatLinearPCM,format.mFormatFlags & kAudioFormatFlagIsFloat != 0,format.mSampleRate>=8000,format.mSampleRate<=192000 else {throw NSError(domain:"Formato estéreo no compatible",code:1)}
            let rate=format.mSampleRate,b=PCMBuffer(rate:rate,initial:initial);buffer=b
            var f=AudioStreamBasicDescription(mSampleRate:rate,mFormatID:kAudioFormatLinearPCM,mFormatFlags:kAudioFormatFlagIsFloat|kAudioFormatFlagIsPacked,mBytesPerPacket:8,mFramesPerPacket:1,mBytesPerFrame:8,mChannelsPerFrame:2,mBitsPerChannel:32,mReserved:0)
            try check(AudioQueueNewOutput(&f,{ context,q,buf in
                guard let context else{return};let ring=Unmanaged<PCMBuffer>.fromOpaque(context).takeUnretainedValue()
                let frames=Int(buf.pointee.mAudioDataBytesCapacity)/8
                ring.render(buf.pointee.mAudioData.assumingMemoryBound(to:Float.self),frames:frames)
                buf.pointee.mAudioDataByteSize=UInt32(frames*8)
                if AudioQueueEnqueueBuffer(q,buf,0,nil) != noErr {ring.markFailure()}
            },Unmanaged.passUnretained(b).toOpaque(),nil,nil,0,&queue),"Preparar salida")
            guard let q=queue else {throw NSError(domain:"Salida no disponible",code:1)}
            var uid=output.uid as CFString
            try check(withUnsafePointer(to:&uid){AudioQueueSetProperty(q,kAudioQueueProperty_CurrentDevice,$0,UInt32(MemoryLayout<CFString>.size))},"Seleccionar salida")
            let bytes=UInt32(max(128,Int(rate*0.012))*8)
            for _ in 0..<3 {var buf:AudioQueueBufferRef?;try check(AudioQueueAllocateBuffer(q,bytes,&buf),"Reservar búfer");guard let buf else{throw NSError(domain:"Búfer no disponible",code:1)};memset(buf.pointee.mAudioData,0,Int(bytes));buf.pointee.mAudioDataByteSize=bytes;try check(AudioQueueEnqueueBuffer(q,buf,0,nil),"Preparar búfer")}
            try check(AudioQueueStart(q,nil),"Iniciar salida")
            let descriptor:[String:Any]=[kAudioAggregateDeviceNameKey:"Pablo Mixer Tap",kAudioAggregateDeviceUIDKey:UUID().uuidString,kAudioAggregateDeviceIsPrivateKey:true,kAudioAggregateDeviceTapAutoStartKey:true,kAudioAggregateDeviceTapListKey:[[kAudioSubTapUIDKey:tap.uuid.uuidString,kAudioSubTapDriftCompensationKey:true]]]
            try check(AudioHardwareCreateAggregateDevice(descriptor as CFDictionary,&aggregate),"Preparar captura privada")
            let interleaved=format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
            try check(AudioDeviceCreateIOProcIDWithBlock(&io,aggregate,DispatchQueue(label:"com.pabloapps.mixer.capture"),{_,input,_,_,_ in
                let buffers=UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating:input))
                guard let l=buffers.first,let a=l.mData else{return}
                if interleaved { b.append(a.assumingMemoryBound(to:Float.self),nil,frames:Int(l.mDataByteSize)/8) }
                else {guard buffers.count>=2,let r=buffers[1].mData else{return};b.append(a.assumingMemoryBound(to:Float.self),r.assumingMemoryBound(to:Float.self),frames:min(Int(l.mDataByteSize),Int(buffers[1].mDataByteSize))/4)}
            }),"Crear lector de audio")
            guard let io else{throw NSError(domain:"Lector no disponible",code:1)}
            try check(AudioDeviceStart(aggregate,io),"Iniciar control; acepta el permiso de audio si macOS lo solicita");started=true
        } catch {stop();throw error}
    }
    func stop(){
        guard !stopped else{return};stopped=true
        if let io {if started{AudioDeviceStop(aggregate,io)};AudioDeviceDestroyIOProcID(aggregate,io);self.io=nil}
        if aggregate != 0 {AudioHardwareDestroyAggregateDevice(aggregate);aggregate=0}
        if tapID != 0 {AudioHardwareDestroyProcessTap(tapID);tapID=0}
        if let q=queue {AudioQueueStop(q,true);AudioQueueDispose(q,true);queue=nil}
        buffer=nil
    }
    deinit{stop()}
}

struct Setting {var volume:Double=1;var muted=false;var gain:Float{muted ? 0:Float(volume)}}
@MainActor final class MixerModel:ObservableObject {
    @Published var rows:[AppRow]=[];@Published var settings:[pid_t:Setting]=[:];@Published var notes:[pid_t:String]=[:];@Published var output:Output?
    @Published var banner="Elige una app para ajustar su sonido."
    var controlledCount:Int { routes.count }
    private var routes:[pid_t:Route]=[:], routeHealth:[pid_t:(Int,Int,Int)]=[:], timer:Timer?
    private var busy=false
    init(){refresh();timer=Timer.scheduledTimer(withTimeInterval:1,repeats:true){[weak self] _ in Task{@MainActor in self?.refresh()}}}
    func refresh(){
        guard !busy else{return};busy=true;defer{busy=false}
        let newOutput=Output.current(); if newOutput != output {releaseAll(reset:false);output=newOutput}
        if !routes.isEmpty && NSWorkspace.shared.runningApplications.contains(where:{["com.pabloapps.sound","com.pablo.audio-router"].contains($0.bundleIdentifier ?? "")}) {releaseAll();banner="Pablo Sound activo: controles individuales desactivados."}
        guard let newRows=inventory() else {releaseAll(reset:false);banner="No se pudo consultar Core Audio. Audio original restaurado.";return}
        let valid=Set(newRows.map(\.pid));for pid in Array(routes.keys) where !valid.contains(pid){release(pid);settings.removeValue(forKey:pid);notes.removeValue(forKey:pid)}
        for pid in Array(settings.keys) where !valid.contains(pid){settings.removeValue(forKey:pid);notes.removeValue(forKey:pid)}
        rows=newRows
        for row in rows {
            if let route=routes[row.pid] {
                if route.ids != row.audioIDs {release(row.pid);notes[row.pid]="Procesos cambiados; se restableció el audio";settings[row.pid]=Setting();continue}
                let h=route.health(),old=routeHealth[row.pid] ?? (0,0,0)
                let stale=(h.1==old.0 || h.2==old.1) && row.runningOutput ? old.2+1:0
                routeHealth[row.pid]=(h.1,h.2,stale)
                if h.0 || stale>=4 {release(row.pid);settings[row.pid]=Setting();notes[row.pid]="Salida restaurada: no se pudo mantener el control"}
            }
        }
    }
    func selected(_ pid:pid_t)->Setting{settings[pid] ?? Setting()}
    func isControlled(_ pid:pid_t)->Bool{routes[pid] != nil}
    func changeVolume(_ pid:pid_t,_ volume:Double){var v=selected(pid);v.volume=max(0,min(1,volume));v.muted=false;apply(pid,v)}
    func toggleMute(_ pid:pid_t){var v=selected(pid);v.muted.toggle();apply(pid,v)}
    func reset(_ pid:pid_t){release(pid);settings[pid]=Setting();notes[pid]=nil}
    func apply(_ pid:pid_t,_ setting:Setting){
        notes[pid]=nil
        if setting.gain>=1 {reset(pid);return}
        guard let row=rows.first(where:{$0.pid==pid}),!row.audioIDs.isEmpty else {notes[pid]="Abre o reproduce audio primero";return}
        guard let output=Output.current(),output==self.output else {notes[pid]="La salida ha cambiado. Vuelve a intentarlo.";return}
        guard !NSWorkspace.shared.runningApplications.contains(where:{["com.pabloapps.sound","com.pablo.audio-router"].contains($0.bundleIdentifier ?? "")}) else {notes[pid]="Cierra Pablo Sound antes de usar este mezclador";return}
        if let route=routes[pid]{route.set(setting.gain);settings[pid]=setting;return}
        let route=Route(ids:row.audioIDs,output:output)
        do {try route.start(initial:setting.gain);routes[pid]=route;routeHealth[pid]=(0,0,0);settings[pid]=setting;banner="Solo se procesan las apps que has ajustado."}
        catch {notes[pid]=error.localizedDescription;settings[pid]=Setting();banner="No se activó el control. Audio original conservado."}
    }
    func release(_ pid:pid_t){routes.removeValue(forKey:pid)?.stop();routeHealth.removeValue(forKey:pid)}
    func releaseAll(reset:Bool=true){for pid in Array(routes.keys){release(pid)};settings=[:];if reset{notes=[:];banner="Audio original restaurado."}}
}

struct MixerView:View {
    @ObservedObject var model:MixerModel
    @State private var activeOnly=false
    @AppStorage("showQuickStart") private var showGuide=true
    private var visibleRows:[AppRow]{model.rows.filter{!activeOnly || $0.runningOutput || model.isControlled($0.pid)}}
    var body:some View {
        VStack(alignment:.leading,spacing:0){
            HStack(alignment:.center,spacing:14){
                Image(nsImage:NSApp.applicationIconImage).resizable().frame(width:58,height:58)
                VStack(alignment:.leading,spacing:5){Text("Pablo Mixer").font(.system(size:28,weight:.semibold));Label(model.output?.name ?? "Sin salida disponible",systemImage:"speaker.wave.2").foregroundStyle(.secondary).font(.subheadline)}
                Spacer();Button("Restablecer todo",systemImage:"arrow.counterclockwise"){model.releaseAll()}.buttonStyle(.bordered)
            }.padding(22)
            DisclosureGroup("Guía rápida / Quick start",isExpanded:$showGuide){
                VStack(alignment:.leading,spacing:6){
                    Text("1. Abre una aplicación y empieza a reproducir audio.")
                    Text("2. Baja su volumen o pulsa el altavoz. macOS pedirá permiso para captar audio del sistema la primera vez; se procesa en el Mac, sin guardar grabaciones.")
                    Text("3. Vuelve al 100% o pulsa Restablecer todo para recuperar el audio original. Cerrar la ventana no detiene los controles; usa Salir en el menú.")
                }.font(.caption).foregroundStyle(.secondary).padding(.vertical,8)
            }.padding(.horizontal,22).padding(.bottom,12)
            Divider();HStack{Text("Aplicaciones abiertas").font(.headline);Text("\(model.rows.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary);Spacer();Toggle("Solo con audio",isOn:$activeOnly).toggleStyle(.switch).controlSize(.small)}.padding(.horizontal,22).padding(.vertical,12)
            ScrollView{LazyVStack(spacing:10){
            if visibleRows.isEmpty{
                ContentUnavailableView("No hay aplicaciones para mostrar",systemImage:"speaker.slash",description:Text(activeOnly ? "Inicia una reproducción o desactiva Solo con audio." : "Abre primero una aplicación que reproduzca audio."))
            }
            ForEach(visibleRows){row in
                let setting=model.selected(row.pid)
                HStack(spacing:12){
                    if let icon=row.icon{Image(nsImage:icon).resizable().frame(width:38,height:38)}else{Image(systemName:"app").font(.title2).frame(width:38,height:38)}
                    VStack(alignment:.leading,spacing:4){Text(row.name).font(.headline).lineLimit(1);Text(model.notes[row.pid] ?? (model.isControlled(row.pid) ? "Volumen individual" : row.runningOutput ? "Salida de audio activa" : "Sin audio activo")).font(.caption).foregroundStyle(model.notes[row.pid]==nil ? Color.secondary:Color.orange).lineLimit(2)}.frame(minWidth:140,maxWidth:.infinity,alignment:.leading)
                    Slider(value:Binding(get:{model.selected(row.pid).volume},set:{model.changeVolume(row.pid,$0)}),in:0...1).frame(width:140).disabled(row.audioIDs.isEmpty)
                    Text(setting.muted ? "Mute" : "\(Int(setting.volume*100)) %").font(.system(.subheadline,design:.monospaced)).foregroundStyle(setting.muted ? Color.orange : Color.primary).frame(width:54,alignment:.trailing)
                    Button{model.toggleMute(row.pid)}label:{Image(systemName:setting.muted ? "speaker.slash.fill":"speaker.wave.2.fill").frame(width:22)}.buttonStyle(.bordered).tint(setting.muted ? .orange:.primary).disabled(row.audioIDs.isEmpty).help("Silenciar o activar sonido")
                }.padding(13).background(.quaternary.opacity(0.35),in:RoundedRectangle(cornerRadius:14))
            }}.padding(.horizontal,22).padding(.bottom,16)}
            Divider();HStack{Image(systemName:"checkmark.shield").foregroundStyle(.secondary);Text(model.banner).font(.caption).foregroundStyle(.secondary);Spacer();Text("Sigue activo al cerrar la ventana").font(.caption2).foregroundStyle(.secondary)}.padding(14)
        }.frame(minWidth:620,minHeight:380)
    }
}
final class MixerDelegate:NSObject,NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool {false}
}
struct MixerMenu:View {
    @ObservedObject var model:MixerModel
    @Environment(\.openWindow) private var openWindow
    var body:some View {
        Text(model.output?.name ?? "Sin salida")
        Button("Abrir Pablo Mixer"){openWindow(id:"mixer");NSApp.activate(ignoringOtherApps:true)}
        Button("Guía rápida"){UserDefaults.standard.set(true,forKey:"showQuickStart");openWindow(id:"mixer");NSApp.activate(ignoringOtherApps:true)}
        Button("Restablecer todo"){model.releaseAll()}
        Divider()
        Button("Salir de Pablo Mixer"){model.releaseAll();NSApp.terminate(nil)}
    }
}
@main struct PabloMixer:App {
    @NSApplicationDelegateAdaptor(MixerDelegate.self) private var delegate
    @StateObject private var model=MixerModel()
    var body:some Scene {
        Window("Pablo Mixer",id:"mixer"){MixerView(model:model).onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)){_ in model.releaseAll()}}
        .defaultSize(width:680,height:570)
        .commands {
            CommandGroup(after:.help) {
                Button("Guía rápida / Quick start"){UserDefaults.standard.set(true,forKey:"showQuickStart")}
            }
        }
        MenuBarExtra("Pablo Mixer",systemImage:"slider.vertical.3"){MixerMenu(model:model)}
    }
}

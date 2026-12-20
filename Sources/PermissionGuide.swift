import SwiftUI
import AVFoundation
import ApplicationServices

@MainActor
final class PermissionGuide:ObservableObject {
    enum Access:String,CaseIterable {
        case microphone="麦克风", controls="辅助功能", screen="屏幕与系统录音"
        var icon:String {
            switch self {
            case .microphone:return "mic"
            case .controls:return "cursorarrow.click"
            case .screen:return "macwindow"
            }
        }
        var purpose:String {
            switch self {
            case .microphone:return "自动聆听，联网时附近谈话的转写也可能发给 He。"
            case .controls:return "让独立光标点击其他应用中的控件。"
            case .screen:return "He 判断需要看屏幕时发送前台窗口截图。"
            }
        }
        var pane:String {
            switch self {
            case .microphone:return "Microphone"
            case .controls:return "Accessibility"
            case .screen:return "ScreenCapture"
            }
        }
        var granted:Bool {
            switch self {
            case .microphone:return AVCaptureDevice.authorizationStatus(for:.audio) == .authorized
            case .controls:return AXIsProcessTrusted()
            case .screen:return CGPreflightScreenCaptureAccess()
            }
        }
    }
    @Published private(set) var allowed=Set<Access>()
    @Published private(set) var requested=Set<Access>()
    var ready:Bool {allowed.count==Access.allCases.count}
    func refresh(){
        let current=Set(Access.allCases.filter{$0.granted})
        if current != allowed {allowed=current}
    }
    func authorize(_ item:Access){
        refresh()
        guard !allowed.contains(item) else {return}
        let first=requested.insert(item).inserted
        if item == .microphone && AVCaptureDevice.authorizationStatus(for:.audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for:.audio){ [weak self] _ in
                DispatchQueue.main.async {self?.refresh()}
            }
            return
        }
        if first && item == .screen {
            _=CGRequestScreenCaptureAccess()
            refresh()
            return
        }
        if first && item == .controls {
            let options=[kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String:true]
            _=AXIsProcessTrustedWithOptions(options as CFDictionary)
        }
        if let url=URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_"+item.pane) {
            NSWorkspace.shared.open(url)
        }
    }
}

struct SetupView:View {
    @ObservedObject var guide:PermissionGuide
    let start:()->Void
    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            HStack(spacing:12) {
                VoiceOrb(size:48,active:false,power:0)
                VStack(alignment:.leading,spacing:4){
                    Text("设置 Groudig").font(.system(size:23,weight:.semibold))
                    Text("请先在「隐私与安全性」中为 Groudig 开启以下权限。")
                        .font(.system(size:12)).foregroundStyle(.secondary)
                }
                Spacer()
            }
            VStack(spacing:0) {
                ForEach(PermissionGuide.Access.allCases,id:\.self){item in
                    if item != .microphone {Divider().padding(.leading,52)}
                    HStack(spacing:12) {
                        Image(systemName:item.icon).font(.system(size:18))
                            .frame(width:26).foregroundStyle(Color.accentColor)
                        VStack(alignment:.leading,spacing:4){
                            Text(item.rawValue).font(.system(size:14,weight:.medium))
                            Text(item.purpose).font(.system(size:12)).foregroundStyle(.secondary)
                                .fixedSize(horizontal:false,vertical:true)
                        }
                        Spacer(minLength:4)
                        if guide.allowed.contains(item) {
                            Label("已开启",systemImage:"checkmark.circle.fill")
                                .foregroundStyle(.green).font(.system(size:12,weight:.medium))
                        } else {
                            Button(guide.requested.contains(item) || item == .controls ? "前往设置":"允许"){
                                guide.authorize(item)
                            }.accessibilityLabel("开启"+item.rawValue)
                        }
                    }.padding(.horizontal,14).frame(height:69)
                }
            }
            .background(.background,in:RoundedRectangle(cornerRadius:14))
            .overlay(RoundedRectangle(cornerRadius:14).strokeBorder(.primary.opacity(0.09)))
            Text("如果列表中没有 Groudig，可点「＋」添加此应用。若系统提示重新打开，请重启 Groudig。开始使用后会持续聆听，右键浮窗可暂停或恢复。")
                .font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(3)
                .fixedSize(horizontal:false,vertical:true)
            HStack {
                Button("退出"){NSApp.terminate(nil)}
                Spacer()
                Text("已开启 \(guide.allowed.count) / 3").foregroundStyle(.secondary)
                Button("重新检查"){guide.refresh()}
                Button("开始使用",action:start).buttonStyle(.borderedProminent)
                    .disabled(!guide.ready).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width:510)
        .background(Color(nsColor:.windowBackgroundColor))
        .task {
            while !Task.isCancelled {
                guide.refresh()
                do {try await Task.sleep(nanoseconds:1_000_000_000)} catch {return}
            }
        }
    }
}

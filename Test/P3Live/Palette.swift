import AppKit

guard CommandLine.arguments.count==3,freopen(CommandLine.arguments[1],"a",stdout) != nil else {exit(2)}
let app=NSApplication.shared
app.setActivationPolicy(.regular)
let win=NSWindow(contentRect:NSRect(x:0,y:0,width:900,height:520),styleMask:[.titled,.closable],backing:.buffered,defer:false)
win.title="Palette   /   配色预览"
win.appearance=NSAppearance(named:.darkAqua)
let root=win.contentView!
func color(_ hex:Int)->NSColor {NSColor(srgbRed:CGFloat(hex>>16)/255,green:CGFloat(hex>>8 & 255)/255,blue:CGFloat(hex & 255)/255,alpha:1)}
func box(_ r:NSRect,_ c:NSColor)->NSView {
 let v=NSView(frame:r);v.wantsLayer=true;v.layer!.cornerRadius=18;v.layer!.backgroundColor=c.cgColor;root.addSubview(v);return v
}
func text(_ value:String,_ x:Int,_ y:Int,_ size:Int,_ c:NSColor = .white)->NSTextField{
 let t=NSTextField(labelWithString:value)
 t.font=NSFont.systemFont(ofSize:CGFloat(size),weight:.semibold);t.textColor=c
 t.frame=NSRect(x:x,y:y,width:840-x,height:size+16);root.addSubview(t);return t
}
win.backgroundColor=color(0x191b23)
let choices=[("蓝色",0x1871dd),("橙色",0xe27335),("紫色",0x8644df),("绿色",0x128966)]
let palette=(CommandLine.arguments.last=="1" ? [2,0,3,1] : [1,3,0,2]).map{choices[$0]}
let card=box(NSRect(x:36,y:192,width:828,height:289),color(0x1871dd))
let name=text("蓝色",68,272,52)
let code=text("#1871DD",70,230,21,NSColor.white.withAlphaComponent(0.86))
let _=text("COLOR   /   PREVIEW",70,420,16)
let _=text("选择卡片颜色",39,131,20)
let mode=CommandLine.arguments.last
// Genuine AppKit controls. The fixture records events, never interprets the speech.
final class Swatches:NSView { override var isFlipped:Bool {true} }
if mode=="scroll" {
    _=NSEvent.addLocalMonitorForEvents(matching:.scrollWheel) { event in
        print("WHEEL",ProcessInfo.processInfo.systemUptime,event.locationInWindow,event.scrollingDeltaY);fflush(stdout)
        return event
    }
    let scroll=NSScrollView(frame:NSRect(x:371,y:215,width:460,height:240))
    scroll.hasVerticalScroller=true
    scroll.drawsBackground=false
    let doc=Swatches(frame:NSRect(x:0,y:0,width:436,height:1440))
    for index in 0..<24 {
        let row=NSTextField(labelWithString:String(format:"   %02d      ",index+1)+choices[index%4].0)
        row.frame=NSRect(x:0,y:index*60,width:436,height:54)
        row.drawsBackground=true;row.backgroundColor=color(choices[index%4].1).blended(withFraction:0.45,of:.black)
        row.textColor = .white;row.font=NSFont.systemFont(ofSize:24,weight:.medium)
        doc.addSubview(row)
    }
    scroll.documentView=doc;root.addSubview(scroll)
    scroll.contentView.postsBoundsChangedNotifications=true
    _=NotificationCenter.default.addObserver(forName:NSView.boundsDidChangeNotification,object:scroll.contentView,queue:.main){ note in
        if let clip=note.object as? NSClipView {print("SCROLL",ProcessInfo.processInfo.systemUptime,clip.bounds.minY);fflush(stdout)}
    }
}
if mode=="input" {
    let field=NSTextField(frame:NSRect(x:374,y:292,width:422,height:45))
    field.font=NSFont.systemFont(ofSize:24);field.placeholderString="搜索框"
    field.setAccessibilityLabel("搜索框")
    root.addSubview(field);win.initialFirstResponder=nil
    _=NotificationCenter.default.addObserver(forName:NSControl.textDidChangeNotification,object:field,queue:.main){ note in
        if let f=note.object as? NSTextField {print("INPUT",ProcessInfo.processInfo.systemUptime,f.stringValue);fflush(stdout)}
    }
}
class Handler:NSObject {
 var buttons=[(NSButton,NSView)]()
 var moved=false
 @objc func change(_ b:NSButton){
   let (n,c)=palette[b.tag]
   name.stringValue=n;code.stringValue=String(format:"#%06X",c)
   card.layer!.backgroundColor=color(c).cgColor
   print("SELECT",n,ProcessInfo.processInfo.systemUptime);fflush(stdout)
   if CommandLine.arguments.last=="move",!moved {
       moved=true
       let a=buttons[0].0.frame,b=buttons[1].0.frame
       buttons[0].0.frame=b;buttons[0].1.frame=b
       buttons[1].0.frame=a;buttons[1].1.frame=a
       print("MOVED",ProcessInfo.processInfo.systemUptime);fflush(stdout)
   }
 }
}
let h=Handler()
for (i,(n,c)) in palette.enumerated(){
 let f=NSRect(x:36+i*211,y:38,width:195,height:76)
 let background=box(f,color(c))
 let b=NSButton(title:n,target:h,action:#selector(Handler.change(_:)))
 b.frame=f;b.isBordered=false;b.font=NSFont.systemFont(ofSize:21,weight:.semibold);b.contentTintColor = .white
 b.tag=i;root.addSubview(b);print(n,f)
 h.buttons.append((b,background))
}
let monitor=NSEvent.addLocalMonitorForEvents(matching:[.leftMouseDown,.leftMouseUp]){e in print(ProcessInfo.processInfo.systemUptime,e.type,e.type == .leftMouseDown ? "down":"up",e.locationInWindow);fflush(stdout);return e}
if mode=="hover" {
    win.acceptsMouseMovedEvents=true
    let highlight=text("",388,310,25)
    _=NSEvent.addLocalMonitorForEvents(matching:.mouseMoved) { event in
        if let target=h.buttons.first(where:{$0.0.frame.contains(event.locationInWindow)})?.0 {
            highlight.stringValue="光标经过   "+target.title
            print("HOVER",ProcessInfo.processInfo.systemUptime,target.title);fflush(stdout)
        }
        return event
    }
}
win.center()
DispatchQueue.main.async {
    win.makeKeyAndOrderFront(nil)
    if mode=="input" {win.makeFirstResponder(nil)}
    app.activate()
    print("WINDOW",win.windowNumber)
    fflush(stdout)
}
app.run()

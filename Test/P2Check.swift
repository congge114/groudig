import Foundation

/// Uses only scratch files and synthetic AX metadata. No screen or model access.
@main @MainActor
enum P2Check {
    static func main() throws {
        let suite="local.groudig.check."+UUID().uuidString
        let db=UserDefaults(suiteName:suite)!
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let file=dir.appendingPathComponent("routes.json")
        defer {db.removePersistentDomain(forName:suite);try? FileManager.default.removeItem(at:dir)}
        var memory=InterfaceMemory(file:file,defaults:db)
        let goal="打开图层设置"
        let controls=[("btn","图层"),("input","不能保存这段文字"),("btn","画布")]
        func page(_ controls:[(String,String)],_ bundle:String="test.app",_ version:String="1",_ window:UInt32=7) -> InterfaceMemory.Page? {
            memory.page(bundle:bundle,version:version,window:window,controls:controls)
        }
        var checks=0
        func check(_ ok:Bool,_ message:String) {
            precondition(ok,message)
            print("PASS",message)
            checks+=1
        }
        let first=page(controls)!
        let next=page([("btn","设置"),("btn","返回")])!
        var trial=InterfaceMemory.Trial(generation:memory.generation)
        trial.add(page:first,id:0,changed:true,journalID:UUID())
        let last=UUID()
        trial.add(page:next,id:0,changed:true,journalID:last)
        check(!memory.finish(trial,words:goal,result:next,verified:false),"拒绝未确认结果")
        check(!memory.finish(trial,words:goal,result:page(controls,"test.app","1",9),verified:true),"拒绝跨窗口结果")
        check(!memory.finish(trial,words:"删除图层",result:next,verified:true),"拒绝风险指令")
        check(!FileManager.default.fileExists(atPath:file.path),"失败没有生成记录")
        check(memory.finish(trial,words:goal,result:next,verified:true),"写入已核实的两步路线")
        let saved=try String(contentsOf:file,encoding:.utf8)
        check(!["图层","画布","不能保存","设置","返回"].contains(where:{saved.contains($0)}),"文件无标题、控件和指令明文")
        let attrs=try FileManager.default.attributesOfItem(atPath:file.path)
        check(attrs[.posixPermissions] as? Int == 0o600,"仅文件所有者可读写")
        memory=InterfaceMemory(file:file,defaults:db)
        let moved=page([("btn","画布"),("btn","图层"),("input","已改变")],"test.app","1",99)
        func hint(_ screen:InterfaceMemory.Page?,_ words:String="打开图层设置",_ prefix:[InterfaceMemory.Step]=[]) -> Int? {
            memory.suggestion(for:screen,words:words,after:prefix)
        }
        check(hint(moved,"请打开图层设置")==1,"重启后按新编号匹配，忽略输入值")
        check(hint(next)==nil,"不能跳过尚未完成的第一步")
        check(hint(next,goal,[trial.steps[0]])==0,"前序步骤一致才匹配第二步")
        check(hint(page(controls,"other.app"))==nil,"隔离不同应用")
        check(hint(page(controls,"test.app","2"))==nil,"应用更新后失效")
        check(hint(moved,"不要打开图层设置")==nil,"否定指令不复用")
        check(hint(moved,"打开图层设置然后导出")==nil,"修改目标不复用")
        check(hint(page([("btn","画布")]))==nil,"目标消失不复用")
        check(hint(page(controls+[("btn","导出")]))==nil,"界面结构变化不复用")
        check(page([("btn","图层"),("btn","图层")])?.step(0)==nil,"同名控件弃用")
        check(page([("input","账号"),("btn","支付")])==nil,"不存输入框和风险控件")
        var invalid=InterfaceMemory.Trial(generation:memory.generation)
        invalid.add(page:first,id:0,changed:false,journalID:UUID())
        check(invalid.invalid,"无变化不学习")
        check(memory.finish(trial,words:goal,result:next,verified:true) && memory.routes.count==1 && memory.routes[0].uses==2,"合并重复路线")
        var conflict=InterfaceMemory.Trial(generation:memory.generation)
        let conflictID=UUID()
        conflict.add(page:first,id:2,changed:true,journalID:conflictID)
        memory.finish(conflict,words:goal,result:next,verified:true)
        check(hint(first)==nil,"历史路线冲突时不建议")
        memory.undo(conflictID)
        check(hint(first)==0,"撤销后移除对应经验")
        memory.enabled=false
        check(hint(first)==nil && !InterfaceMemory(file:file,defaults:db).enabled,"禁用状态持久化并暂停匹配")
        memory.enabled=true
        check(!memory.finish(trial,words:goal,result:next,verified:true),"关闭再开启后不接纳旧任务")
        memory.clear(bundle:"other.app")
        check(hint(first)==0,"按应用清理时保留其他记录")
        memory.clear(bundle:"test.app")
        check(memory.routes.isEmpty && !FileManager.default.fileExists(atPath:file.path),"清空后删除经验文件")
        print("P2 checks",checks)
    }
}

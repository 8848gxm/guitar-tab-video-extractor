import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Explicit human review of two source fragments. No default placement is a confirmed join.
struct RecoveryReviewView: View {
    let project: RecoveryProject
    let directory: URL
    @State private var selected=0
    @State private var offset:Double=0
    @State private var savedOffset:Double?
    @State private var zoom:Double=1
    @State private var draggingStart:Double?
    @State private var left:NSImage?
    @State private var right:NSImage?
    @State private var message="相邻片段默认独立；请对照原始帧检查重叠和缺口。"
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text("分段恢复 · 连接校正（每个边界均需人工确认）").font(.headline)
            if project.segments.count<2 { Text("当前只有一个片段，暂无连接可调整。") }
            else {
                Picker("左侧片段",selection:$selected) {
                    ForEach(0..<(project.segments.count-1),id:\.self) { i in
                        let s=project.segments[i];Text("片段 \(s.id) · 帧 \(s.firstIndex)–\(s.lastIndex)").tag(i)
                    }
                }.onChange(of:selected){ _ in load() }
                if let left,let right {
                    Text("左：帧 \(project.segments[selected].firstIndex)–\(project.segments[selected].lastIndex)；右：帧 \(project.segments[selected+1].firstIndex)–\(project.segments[selected+1].lastIndex)").font(.caption)
                    Text("⚠︎ 连接尚需核对。左：\(project.segments[selected].warnings.joined(separator:"；")) 右：\(project.segments[selected+1].warnings.joined(separator:"；"))").font(.caption).foregroundColor(.orange).lineLimit(3)
                    HStack {
                        Text("位置 \(Int(offset)) px").monospacedDigit()
                        Slider(value:$offset,in:0...Double(Int(left.size.width)+5000),step:1)
                        Button("缩小"){zoom=max(0.25,zoom/1.25)}
                        Button("放大"){zoom=min(4,zoom*1.25)}
                        Text("\(Int(zoom*100))%")
                    }
                    ScrollView([.horizontal,.vertical]) {
                        ZStack(alignment:.topLeading) {
                            Image(nsImage:left).resizable().frame(width:left.size.width*zoom,height:left.size.height*zoom)
                            Image(nsImage:right).resizable().frame(width:right.size.width*zoom,height:right.size.height*zoom)
                                .opacity(0.65).offset(x:offset*zoom)
                                .gesture(DragGesture().onChanged { v in
                                    if draggingStart == nil { draggingStart=offset }
                                    offset=max(0,min(Double(Int(left.size.width)+5000),draggingStart!+v.translation.width/zoom))
                                }.onEnded { _ in draggingStart=nil })
                        }.frame(width:max(left.size.width,offset+right.size.width)*zoom,height:max(left.size.height,right.size.height)*zoom,alignment:.topLeading)
                    }.frame(minHeight:180,maxHeight:360).background(Color.gray.opacity(0.12))
                    HStack {
                        Button("确认并保存连接") { save(left:left) }
                        Button("撤销调整") { offset=savedOffset ?? Double(left.size.width);message="已撤销未保存调整；原始片段不变。" }
                        Button("保留为独立片段") { separate(left:left) }
                        Button("导出这两个片段的校正图…") { export(left:left,right:right) }.disabled(savedOffset == nil || abs(offset-(savedOffset ?? -1))>0.5)
                        Button("导出已确认连续组…") { exportChain() }.disabled(savedOffset == nil || abs(offset-(savedOffset ?? -1))>0.5)
                    }
                    if offset > left.size.width { Text("⚠︎ 存在 \(Int(offset-left.size.width)) 像素的未知缺口；导出时以粉色标记，不能视为完整谱面。") .font(.caption).foregroundColor(.orange) }
                    Text(message).font(.caption).textSelection(.enabled)
                } else { Text("该连接包含无法读取的片段；保留独立并查看原始帧。") }
            }
        }.onAppear { load() }
    }
    private func load() {
        guard project.segments.count>=2,selected>=0,selected+1<project.segments.count else{return}
        let a=project.segments[selected],b=project.segments[selected+1]
        left=a.imageFile.flatMap { NSImage(contentsOf:directory.appendingPathComponent($0)) };right=b.imageFile.flatMap { NSImage(contentsOf:directory.appendingPathComponent($0)) }
        do { let old=try LongSequenceRecovery.corrections(directory).first { $0.leftSegment==a.id && $0.rightSegment==b.id };savedOffset=old.map{Double($0.offsetX)};offset=savedOffset ?? Double(left?.size.width ?? 0);message=old == nil ? "未确认连接；默认并排只是预览，不能视为连续谱面。" : "已载入此前保存的人工位置；请继续核对。" }
        catch { savedOffset=nil;offset=Double(left?.size.width ?? 0);message="无法读取校正记录：\(error.localizedDescription)；原记录未修改。" }
    }
    private func save(left:NSImage) {
        let a=project.segments[selected],b=project.segments[selected+1],value=Int(offset.rounded()),gap=max(0,value-Int(left.size.width))
        do { try LongSequenceRecovery.saveCorrection(RecoveryCorrection(leftSegment:a.id,rightSegment:b.id,offsetX:value,gapPixels:gap,confirmedAt:Date()),directory:directory);savedOffset=Double(value);offset=Double(value);message="已保存人工位置。原始片段保留，音符和缺口仍需核对。" }
        catch { message="保存校正失败：\(error.localizedDescription)" }
    }
    private func separate(left:NSImage) {
        let a=project.segments[selected],b=project.segments[selected+1]
        do { try LongSequenceRecovery.removeCorrection(left:a.id,right:b.id,directory:directory);savedOffset=nil;offset=Double(left.size.width);message="已保留为独立片段；不声称连接或内容连续。" }
        catch { message="无法更新校正记录：\(error.localizedDescription)" }
    }
    private func exportChain() {
        do {
            let corrections=try LongSequenceRecovery.corrections(directory)
            let (chain,links)=RecoveryJoin.confirmedChain(project:project,corrections:corrections,start:selected)
            guard chain.count>=2 else { message="当前片段之后没有已确认的连接。";return }
            let images=try chain.map { segment -> CGImage in
                guard let name=segment.imageFile,let image=Stitcher.loadCGImage(directory.appendingPathComponent(name)) else { throw NSError(domain:"导出",code:2,userInfo:[NSLocalizedDescriptionKey:"连续组包含无法读取的片段。"] ) };return image
            }
            let rendered=try RecoveryJoin.renderChain(images:images,offsets:links.map(\.offsetX))
            let panel=NSSavePanel();panel.allowedContentTypes=[.png];panel.nameFieldStringValue="已确认连续组-\(chain.first!.id)-\(chain.last!.id)-待核对.png"
            guard panel.runModal() == .OK,let url=panel.url else { return }
            let jsonURL=url.deletingPathExtension().appendingPathExtension("json")
            guard !FileManager.default.fileExists(atPath:url.path),!FileManager.default.fileExists(atPath:jsonURL.path) else { message="PNG 或 JSON 已存在，请选择新文件名。";return }
            let record=RecoveryChainExport(schemaVersion:1,sourceDirectory:project.sourceDirectory,recoveryDirectory:directory.path,timelineBasis:project.timelineBasis,segments:chain,corrections:links,canvasPositions:rendered.positions,warning:"人工确认候选，缺口以粉色标记；不保证全曲完整或播放器时间准确。")
            let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys];encoder.dateEncodingStrategy = .iso8601
            let metadata=try encoder.encode(record);guard let png=NSBitmapImageRep(cgImage:rendered.image).representation(using:.png,properties:[:]) else { throw NSError(domain:"导出",code:3) }
            try png.write(to:url,options:.withoutOverwriting)
            do { try metadata.write(to:jsonURL,options:.withoutOverwriting) } catch { message="PNG 已保存，但 JSON 未保存：\(error.localizedDescription)。请保留恢复项目。";return }
            message="已导出 \(chain.count) 段的人工连续组与 JSON；遇到未确认边界即停止，不能视为全曲完整。"
        } catch { message="导出连续组失败：\(error.localizedDescription)" }
    }
    private func export(left:NSImage,right:NSImage) {
        guard let savedOffset, abs(offset-savedOffset)<0.5 else { return }
        let panel=NSSavePanel();panel.allowedContentTypes=[.png];panel.nameFieldStringValue="校正片段-\(project.segments[selected].id)-\(project.segments[selected+1].id)-待核对.png"
        guard panel.runModal() == .OK,let url=panel.url else{return}
        guard !FileManager.default.fileExists(atPath:url.path) else { message="请选择新文件名，未覆盖已有文件。";return }
        do { let l=try Stitcher.bitmap(left),r=try Stitcher.bitmap(right),out=try RecoveryJoin.render(left:l,right:r,offset:Int(savedOffset));guard let data=NSBitmapImageRep(cgImage:out).representation(using:.png,properties:[:]) else { throw NSError(domain:"导出",code:1) };try data.write(to:url,options:.withoutOverwriting);message="已导出人工校正副本；它不代表整首谱面完整。" }
        catch { message="导出失败：\(error.localizedDescription)" }
    }
}

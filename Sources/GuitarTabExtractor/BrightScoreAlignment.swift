import Foundation
import CoreGraphics
import Accelerate

// Conservative bright-score alignment candidate. Correlation cannot prove note fidelity.
enum BrightMatcher {
    struct Feature { let width: Int; let height: Int; let values: [Float]; let energy: [Float] }
    struct Peak { let shift: Int; let score: Float; let margin: Float }
    static func feature(_ image: CGImage) -> Feature? {
        let w=image.width, originalHeight=image.height, height=(originalHeight+1)/2
        var rgba=[UInt8](repeating:0,count:w*originalHeight*4)
        let ok=rgba.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx=CGContext(data:ptr.baseAddress,width:w,height:originalHeight,bitsPerComponent:8,bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image,in:CGRect(x:0,y:0,width:w,height:originalHeight)); return true
        }
        guard ok else { return nil }
        var white=[Float](repeating:0,count:w*height)
        for y in 0..<height { for x in 0..<w {
            let i=(2*y*w+x)*4; let r=Int(rgba[i]), g=Int(rgba[i+1]), b=Int(rgba[i+2]);let low=min(r,g,b), high=max(r,g,b)
            if y >= 10 && high-low < 75 { white[y*w+x]=Float(max(low-105,0)) }
        }}
        var values=[Float](repeating:0,count:w*height), energy=[Float](repeating:0,count:w+1)
        for y in 0..<height {
            let start=y*w; let mean=white[start..<(start+w)].reduce(Float(0),+)/Float(w)
            for x in 0..<w {
                let v=white[start+x]; let previous=white[((y+height-1)%height)*w+x]
                let f=0.7*max(v-mean,0)+0.3*abs(v-previous)
                values[start+x]=f; energy[x+1]+=f*f
            }
        }
        for x in 1...w { energy[x]+=energy[x-1] }
        return Feature(width:w,height:height,values:values,energy:energy)
    }
    static func scores(_ a: Feature,_ b: Feature)->[Float] {
        guard a.width==b.width && a.height==b.height else{return []}
        let w=a.width, high=Int(Float(w)*0.84); var out=[Float](repeating:0,count:high+1)
        a.values.withUnsafeBufferPointer { ap in b.values.withUnsafeBufferPointer { bp in
            for shift in 0...high {
                let n=w-shift;var sum:Float=0
                for row in 0..<a.height { var dot:Float=0;vDSP_dotpr(ap.baseAddress!+row*w+shift,1,bp.baseAddress!+row*w,1,&dot,vDSP_Length(n));sum += dot }
                let denom=sqrt(max((a.energy[w]-a.energy[shift])*b.energy[n],1e-12));out[shift]=sum/denom
            }
        }}
        return out
    }
    static func peak(_ values:[Float])->Peak? {
        guard let shift=values.indices.max(by:{values[$0]<values[$1]}) else{return nil}
        let second=values.indices.filter{abs($0-shift)>12}.map{values[$0]}.max() ?? 0
        return Peak(shift:shift,score:values[shift],margin:values[shift]-second)
    }
    static func triplet(_ a:CGImage,_ b:CGImage,_ c:CGImage)->(Int,Int,Float)? {
        guard let af=feature(a),let bf=feature(b),let cf=feature(c) else{return nil}
        let bc=scores(bf,cf),ac=scores(af,cf),ab=scores(af,bf)
        guard let bp=peak(bc),let cp=peak(ac),min(bp.score,cp.score)>=0.78,min(bp.margin,cp.margin)>=0.10 else{return nil}
        let predicted=cp.shift-bp.shift
        guard predicted>=0,predicted<ab.count else{return nil}
        let lo=max(0,predicted-2), hi=min(ab.count-1,predicted+2)
        guard let local=(lo...hi).max(by:{ab[$0]<ab[$1]}),ab[local]>=0.78 else{return nil}
        return (local,bp.shift,min(ab[local],bp.score,cp.score))
    }
    /// Generate a review-only trajectory, retaining static observations for fusion.
    /// Ambiguous steps require a matching three-frame bridge; any large change
    /// is independently rechecked against its neighbouring bridge.
    static func consistentOffsets(count: Int, image: (Int) -> CGImage?) -> (offsets: [Int], confidence: Double)? {
        guard count >= 3, let initial=image(0), var prev=feature(initial) else { return nil }
        var guessed=[Int?](repeating:nil,count:count-1), confidence=1.0
        for i in 0..<(count-1) {
            guard let nextImage=image(i+1), let next=feature(nextImage), let p=peak(scores(prev,next)) else { return nil }
            if p.shift == 0 && p.score >= 0.94 {
                // Repetition can still mimic a stationary frame. This entire path
                // is explicitly a candidate and never marked complete.
                guessed[i]=0; confidence=min(confidence,Double(p.score))
            } else if p.shift > 0 && p.score >= 0.78 && p.margin >= 0.10 {
                guessed[i]=p.shift; confidence=min(confidence,Double(p.score))
            }
            prev=next
        }
        for i in 0..<(count-2) where guessed[i] == nil || guessed[i+1] == nil {
            guard let a=image(i), let b=image(i+1), let c=image(i+2), let (one,two,score)=triplet(a,b,c) else { continue }
            if let known=guessed[i], abs(known-one)>1 { continue }
            if let known=guessed[i+1], abs(known-two)>1 { continue }
            guessed[i]=one; guessed[i+1]=two; confidence=min(confidence,Double(score))
        }
        guard guessed.allSatisfy({ $0 != nil }) else { return nil }
        let result=guessed.map { $0! }
        var recent=[Int]()
        for i in result.indices {
            let shift=result[i]
            if shift > 0 && !recent.isEmpty {
                let median=recent.sorted()[recent.count/2]
                if shift > max(median*3,median+100) {
                    guard i > 0, i+1 < count, let a=image(i-1), let b=image(i), let c=image(i+1),
                          let (one,two,score)=triplet(a,b,c), abs(one-result[i-1])<=1, abs(two-shift)<=1 else { return nil }
                    confidence=min(confidence,Double(score))
                }
            }
            if shift>0 { recent.append(shift); if recent.count>5 { recent.removeFirst() } }
        }
        return (result,confidence)
    }

}

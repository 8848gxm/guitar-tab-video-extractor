import AppKit
import CoreGraphics
import Foundation

/// Optional visual enhancement, not notation recognition. It cannot reconstruct hidden ink.
/// Local contrast is processed in bounded tiles to avoid a second full-resolution float image.
enum WhiteScoreConverter {
    static func convert(_ input: CGImage) throws -> CGImage {
        let w=input.width,h=input.height
        guard w>0,h>0,w <= 50_000_000 / h else { throw NSError(domain:"白底谱面",code:1,userInfo:[NSLocalizedDescriptionKey:"图片超过 5000 万像素，暂不能进行白底转换。原图未更改。"] ) }
        guard let result=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { throw NSError(domain:"白底谱面",code:2) }
        let tile=1024, radius=8
        var totalBrightness:UInt64=0, totalPixels:UInt64=0
        for x0 in stride(from:0,to:w,by:tile) {
            let x1=min(w,x0+tile),left=max(0,x0-radius),right=min(w,x1+radius),tw=right-left
            guard let part=input.cropping(to:CGRect(x:left,y:0,width:tw,height:h)) else { throw NSError(domain:"白底谱面",code:3) }
            var src=[UInt8](repeating:0,count:tw*h*4)
            let ok=src.withUnsafeMutableBytes { raw -> Bool in
                guard let ctx=CGContext(data:raw.baseAddress,width:tw,height:h,bitsPerComponent:8,bytesPerRow:tw*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                ctx.draw(part,in:CGRect(x:0,y:0,width:tw,height:h)); return true
            }
            guard ok else { throw NSError(domain:"白底谱面",code:4) }
            // A summed-area table gives the local mean in constant time per pixel.
            let stride=tw+1;var integral=[UInt64](repeating:0,count:(h+1)*stride)
            for y in 0..<h { var running:UInt64=0
                for x in 0..<tw { let i=(y*tw+x)*4; let v=min(src[i],src[i+1],src[i+2]);running+=UInt64(v);integral[(y+1)*stride+x+1]=integral[y*stride+x+1]+running }
            }
            let ow=x1-x0;var dst=[UInt8](repeating:255,count:ow*h*4)
            for y in 0..<h { for x in 0..<ow {
                let sx=x0-left+x,si=(y*tw+sx)*4
                let r=Int(src[si]),g=Int(src[si+1]),b=Int(src[si+2]), low=min(r,g,b),high=max(r,g,b)
                totalBrightness+=UInt64(low);totalPixels+=1
                let ax=max(0,sx-radius),bx=min(tw,sx+radius+1),ay=max(0,y-radius),by=min(h,y+radius+1)
                let sum=integral[by*stride+bx]+integral[ay*stride+ax]-integral[ay*stride+bx]-integral[by*stride+ax]
                let mean=Double(sum)/Double((bx-ax)*(by-ay))
                let contrast=max(0,min(1,(Double(low)-mean-12)/30))
                let neutral=max(0,min(1,1-Double(high-low)/90))
                let value=UInt8(max(0,min(255,Int((255*(1-contrast*neutral)).rounded()))))
                let di=(y*ow+x)*4;dst[di]=value;dst[di+1]=value;dst[di+2]=value;dst[di+3]=255
            }}
            guard let provider=CGDataProvider(data:Data(dst) as CFData),let tileImage=CGImage(width:ow,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:ow*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent) else { throw NSError(domain:"白底谱面",code:5) }
            result.draw(tileImage,in:CGRect(x:x0,y:0,width:ow,height:h))
        }
        guard totalPixels>0,Double(totalBrightness)/Double(totalPixels)<165 else { throw NSError(domain:"白底谱面",code:6,userInfo:[NSLocalizedDescriptionKey:"此转换针对深色画面中的浅色谱线；图片整体较亮，无法可靠转换。原图未更改。"] ) }
        guard let image=result.makeImage() else { throw NSError(domain:"白底谱面",code:7) };return image
    }
}

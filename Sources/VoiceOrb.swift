import SwiftUI

struct VoiceOrb:View {
    let size:CGFloat
    let active:Bool
    let power:Double
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body:some View {
        let light=active ? power:0
        ZStack {
            if #available(macOS 26.0,*),!opaque {
                // Reduce the apparent blur radius so the backdrop remains visible
                // even at the floating panel's 48 pt diameter.
                let scale:CGFloat=8
                Color.clear.frame(width:size*scale,height:size*scale)
                    .glassEffect(.clear, in:PetalLens())
                    .scaleEffect(1/scale)
                    .frame(width:size,height:size)
                    .allowsHitTesting(false)
            }
            FlowFrame(size:size,active:active,light:light,opaque:opaque)
                .animation(reduceMotion ? nil:.easeOut(duration:0.09),value:light)
        }
        .frame(width:size,height:size)
        .accessibilityHidden(true)
    }
}

struct FlowFrame:View {
    let size:CGFloat
    let active:Bool
    let light:Double
    let opaque:Bool
    var body:some View {
        ZStack {
            Image(decorative:Glass.still,scale:3)
                .resizable()
                .frame(width:size*120/110,height:size*120/110)
                .brightness(active ? 0.36*light : -0.045)
                .opacity(opaque ? 1:0.56+0.36*light)
                .shadow(color:Color(red:0.18,green:0.73,blue:1).opacity(0.62*light),radius:size*0.068)
                .frame(width:size,height:size)
            Canvas {ctx,_ in
                ctx.scaleBy(x:size/110,y:size/110)
                let mark=CursorGlyph.path
                ctx.fill(mark,with:.linearGradient(Gradient(colors:[
                    Color(red:0.13,green:0.21,blue:0.28),Color(red:0.025,green:0.055,blue:0.11)
                ]),startPoint:CGPoint(x:42,y:34),endPoint:CGPoint(x:51,y:67)))
                ctx.stroke(mark,with:.color(.white.opacity(0.34)),lineWidth:0.85)
                ctx.clip(to:mark)
                ctx.fill(mark,with:.radialGradient(Gradient(colors:[.white.opacity(0.22),.clear]),center:CGPoint(x:47,y:36),startRadius:0,endRadius:9))
            }
        }
        .frame(width:size,height:size)
    }
}

// Shade the fixed lens once. Only the overall brightness and halo respond to sound.
private enum Glass {
    static let n=180
    // One continuous lens with six softly rounded facets.
    static func field(_ x:Double,_ y:Double)->Double {
        let dx=x-55,dy=y-55
        let angle=atan2(dy,dx)
        return hypot(dx,dy)-51.4-1.85*cos(6*angle+0.66)
    }
    static let still:CGImage = {
        var rgba=[UInt8](repeating:0,count:n*n*4)
        for row in 0..<n {
            for col in 0..<n {
                let x=(Double(col)+0.5)*120/Double(n)-5,y=(Double(row)+0.5)*120/Double(n)-5
                let z = -field(x,y)
                if z < -0.35 {continue}
                func spot(_ cx:Double,_ cy:Double,_ w:Double,_ h:Double,_ slope:Double=0)->Double {
                    let u=(x-cx)/w,v=(y-cy-(x-cx)*slope)/h
                    return exp(-u*u-v*v)
                }
                let dx=field(x+0.5,y)-field(x-0.5,y)
                let dy=field(x,y+0.5)-field(x,y-0.5)
                let incidence=max(0,-0.72*dx-0.69*dy)
                let bevel=exp(-z*z/118)
                let rim=exp(-0.67*(z-1)*(z-1))
                var shine=0.29*rim+0.115*bevel+0.38*rim*incidence
                shine+=0.15*incidence*bevel-0.08*exp(-0.34*(z-3.5)*(z-3.5))
                // Softbox glints stay fixed on the glass when the speaker gets louder.
                shine+=0.22*spot(31,20,18,8,-0.45)+0.15*spot(17,49,13,24)
                shine+=0.57*spot(36,12,10,1.8,-0.43)+0.17*spot(31,15,9,2.6,-0.62)
                shine+=0.33*spot(11,40,2.0,9,-0.6)+0.18*spot(94,88,9,2.6,-0.73)
                shine+=0.16*spot(71,98,21,7,-0.34)-0.12*spot(55,68,32,23)
                let v=y/110
                let blue=spot(56,78,32,34)
                // A clear perimeter between the reflective lip and the tinted core.
                let t=min(1,max(0,(z-5.5)/2.6))
                let core=t*t*(3-2*t)
                let lip=exp(-1.6*(z-0.95)*(z-0.95))
                let seam=exp(-1.1*(z-5.8)*(z-5.8))
                let coverage=min(1,max(0,0.5+z*1.45))
                let band=0.19+0.59*lip+0.26*seam+0.08*incidence
                let alpha=coverage*(band+(1-band)*core)
                func channel(_ value:Double)->UInt8 {
                    let glass=0.64*value+0.17+0.24*incidence+0.17*lip-0.16*seam
                    let tint=value+shine+0.1*exp(-0.6*(z-8)*(z-8))
                    return UInt8(255*alpha*min(1,max(0,glass+(tint-glass)*core)))
                }
                let i=4*(row*n+col)
                rgba[i]=channel(0.47-0.22*v-0.08*blue)
                rgba[i+1]=channel(0.82-0.13*v+0.015*blue)
                rgba[i+2]=channel(0.99-0.065*v+0.055*blue)
                rgba[i+3]=UInt8(255*alpha)
            }
        }
        return CGImage(width:n,height:n,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:n*4,
            space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),
            provider:CGDataProvider(data:Data(rgba) as CFData)!,decode:nil,shouldInterpolate:true,intent:.defaultIntent)!
    }()
}

// Use the same silhouette for the window compositor and the light field.
private struct PetalLens:Shape {
    static let contour:Path = {
        var path=Path()
        for i in 0..<240 {
            let angle=Double(i)*Double.pi/120
            let x=cos(angle),y=sin(angle)
            var lo=35.0,hi=58.0
            for _ in 0..<10 {
                let r=(lo+hi)*0.5
                if Glass.field(55+x*r,55+y*r)<0 {lo=r} else {hi=r}
            }
            let p=CGPoint(x:55+x*lo,y:55+y*lo)
            if i==0 {path.move(to:p)} else {path.addLine(to:p)}
        }
        path.closeSubpath()
        return path
    }()
    func path(in rect:CGRect)->Path {
        Self.contour.applying(CGAffineTransform(translationX:rect.minX,y:rect.minY)
            .scaledBy(x:rect.width/110,y:rect.height/110))
    }
}

// Shared 110-point artwork. The rounded upper-left tip is the click anchor.
enum CursorGlyph {
    static let path:Path = {
        var mark=Path()
        mark.move(to:CGPoint(x:38,y:47))
        mark.addCurve(to:CGPoint(x:49,y:35),control1:CGPoint(x:35,y:38),control2:CGPoint(x:40,y:32))
        mark.addLine(to:CGPoint(x:70,y:43))
        mark.addCurve(to:CGPoint(x:72,y:57),control1:CGPoint(x:79,y:46),control2:CGPoint(x:80,y:53))
        mark.addCurve(to:CGPoint(x:58,y:71),control1:CGPoint(x:64,y:60),control2:CGPoint(x:61,y:62))
        mark.addCurve(to:CGPoint(x:43,y:67),control1:CGPoint(x:55,y:79),control2:CGPoint(x:45,y:77))
        mark.closeSubpath()
        return mark
    }()
    static let pointer=path.applying(CGAffineTransform(translationX:6,y:6)
        .scaledBy(x:0.54,y:0.54).translatedBy(x:-39,y:-36))
}

import AppKit
let path = URL(fileURLWithPath:CommandLine.arguments[1])
for side in [16,32,128,256,512] {
    for scale in [1,2] {
        let n=side*scale
        let image=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:n,pixelsHigh:n,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current=NSGraphicsContext(bitmapImageRep:image)
        let factor=CGFloat(n)/1024
        let ctx=NSGraphicsContext.current!.cgContext
        ctx.scaleBy(x:factor,y:factor)
        let bg=NSBezierPath(roundedRect:NSRect(x:86,y:86,width:852,height:852),xRadius:196,yRadius:196)
        let top=NSColor(calibratedRed:0.10,green:0.74,blue:0.72,alpha:1)
        let bottom=NSColor(calibratedRed:0.08,green:0.27,blue:0.72,alpha:1)
        NSGradient(starting:bottom,ending:top)?.draw(in:bg,angle:62)
        for i in 0...1 {
            ctx.saveGState()
            if i==1 {ctx.translateBy(x:1024,y:1024);ctx.scaleBy(x:-1,y:-1)}
            ctx.setLineCap(.round);ctx.setLineJoin(.round);ctx.setLineWidth(65)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.move(to:CGPoint(x:288,y:627));ctx.addLine(to:CGPoint(x:740,y:627))
            ctx.move(to:CGPoint(x:622,y:745));ctx.addLine(to:CGPoint(x:740,y:627))
            ctx.addLine(to:CGPoint(x:622,y:509));ctx.strokePath()
            ctx.restoreGState()
        }
        NSGraphicsContext.restoreGraphicsState()
        let name="icon_\(side)x\(side)"+(scale==2 ? "@2x" : "")+".png"
        try image.representation(using:.png,properties:[:])!.write(to:path.appendingPathComponent(name))
    }
}

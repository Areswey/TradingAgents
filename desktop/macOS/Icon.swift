// SPDX-License-Identifier: Apache-2.0
import AppKit
let out = URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent("Research.iconset")
try FileManager.default.createDirectory(at:out,withIntermediateDirectories:true)
for points in [16,32,128,256,512] {
  for scale in [1,2] {
    let n=points*scale, z=CGFloat(n)
    let bitmap=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:n,pixelsHigh:n,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current=NSGraphicsContext(bitmapImageRep:bitmap)
    let frame=NSRect(x:z*0.055,y:z*0.055,width:z*0.89,height:z*0.89)
    let tile=NSBezierPath(roundedRect:frame,xRadius:z*0.21,yRadius:z*0.21)
    let gradient=NSGradient(starting:NSColor(srgbRed:0.09,green:0.16,blue:0.29,alpha:1),ending:NSColor(srgbRed:0.16,green:0.39,blue:0.62,alpha:1))!
    gradient.draw(in:tile,angle:45)
    let axis=NSBezierPath()
    axis.move(to:NSPoint(x:z*0.25,y:z*0.70));axis.line(to:NSPoint(x:z*0.25,y:z*0.27));axis.line(to:NSPoint(x:z*0.76,y:z*0.27))
    NSColor.white.withAlphaComponent(0.36).setStroke();axis.lineWidth=z*0.029;axis.lineCapStyle = .round;axis.stroke()
    let line=NSBezierPath()
    for (i,p) in [(0.31,0.39),(0.43,0.57),(0.55,0.48),(0.72,0.70)].enumerated(){
      let point=NSPoint(x:z*p.0,y:z*p.1)
      if i==0 { line.move(to:point) } else { line.line(to:point) }
    }
    NSColor(srgbRed:0.77,green:0.89,blue:1,alpha:1).setStroke();line.lineWidth=z*0.058;line.lineCapStyle = .round;line.lineJoinStyle = .round;line.stroke()
    NSGraphicsContext.restoreGraphicsState()
    try bitmap.representation(using:.png,properties:[:])!.write(to:out.appendingPathComponent("icon_\(points)x\(points)\(scale==2 ? "@2x":"").png"))
  }
}

func be32(_ value:Int)->Data{
  var size=UInt32(value).bigEndian
  return withUnsafeBytes(of:&size){Data($0)}
}
let images=[
  ("icp4","icon_16x16.png"),("icp5","icon_32x32.png"),("icp6","icon_32x32@2x.png"),
  ("ic07","icon_128x128.png"),("ic08","icon_256x256.png"),("ic09","icon_512x512.png"),
  ("ic10","icon_512x512@2x.png")
]
var body=Data()
for (type,name) in images {
  let bytes=try Data(contentsOf:out.appendingPathComponent(name))
  body.append(Data(type.utf8));body.append(be32(bytes.count+8));body.append(bytes)
}
var result=Data("icns".utf8)
result.append(be32(body.count+8));result.append(body)
try result.write(to:out.deletingLastPathComponent().appendingPathComponent("Research.icns"))

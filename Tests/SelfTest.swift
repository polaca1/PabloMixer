import Foundation
import Darwin
@main struct SelfTest {
 static func main() {
  var results=0
  func verify(_ condition:Bool,_ name:String) {if !condition{print("FAIL: \(name)");exit(1)};results+=1;print("PASS: \(name)")}
  func process(_ initial:Float,_ source:[Float],frames:Int)->[Float]{let ring=PCMBuffer(rate:48000,initial:initial);source.withUnsafeBufferPointer{ring.append($0.baseAddress!,nil,frames:source.count/2)};var result=[Float](repeating:99,count:frames*2);result.withUnsafeMutableBufferPointer{ring.render($0.baseAddress!,frames:frames)};return result}
  verify(process(0.5,[0.8,-0.4,0.2,0.6],frames:2)==[0.4,-0.2,0.1,0.3],"50% stereo PCM")
  verify(process(0,[0.7,-0.3],frames:1)==[0,0],"Mute")
  verify(process(1,[0.5,-0.8],frames:2)==[0.5,-0.8,0,0],"Unity and underrun silence")
  verify(process(1,[Float.nan,Float.infinity],frames:1)==[0,0],"Non-finite samples rejected")
  let r=PCMBuffer(rate:8000,initial:1);let source=[Float](repeating:0.5,count:3000);source.withUnsafeBufferPointer{r.append($0.baseAddress!,nil,frames:source.count/2)};verify(r.count<=r.data.count,"Bounded buffer on overflow")
  r.set(0);var out=[Float](repeating:0,count:256);out.withUnsafeMutableBufferPointer{r.render($0.baseAddress!,frames:128)};verify(out[0]<0.5 && out[254]==0,"Smooth mute ramp")
  verify(Setting(volume:0.5,muted:true).gain==0,"Mute overrides slider")
  verify(Setting(volume:0.3,muted:false).gain==Float(0.3),"Unmute restores slider")
  guard let rows=inventory(),Output.current() != nil else{print("FAIL: Core Audio inventory");exit(1)}
  verify(!rows.isEmpty,"Live app list")
  verify(rows.allSatisfy{$0.pid != getpid()},"Own mixer excluded")
  let ids=rows.flatMap{$0.audioIDs};verify(Set(ids).count==ids.count,"No duplicate audio ownership")

  print("\(results) checks passed; no audio capture or recording was initiated")
 }
}

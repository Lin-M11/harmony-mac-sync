import Foundation
import IOBluetooth

func testHFPAlerts() {
    func descriptor(_ uuid: UInt16, _ value: Int) -> IOBluetoothSDPDataElement {
        let protocolID = IOBluetoothSDPDataElement.withType(3, sizeDescriptor: 2, size: 4,
                                                            value: IOBluetoothSDPUUID(uuid32: UInt32(uuid)))!
        let number = IOBluetoothSDPDataElement.withType(1, sizeDescriptor: 2, size: 4,
                                                       value: NSNumber(value: value))!
        return IOBluetoothSDPDataElement.withType(6, sizeDescriptor: 5, size: 10,
                                                 value: [protocolID, number] as NSArray)!
    }
    let real = descriptor(3, 3)
    precondition(HFPService.channel(in: [real]) == 3)
    precondition(HFPService.channel(in: [descriptor(0x100, 3), descriptor(3, 19)]) == 19)
    precondition(HFPService.channel(in: [descriptor(0x100, 3)]) == nil)
    precondition(HFPService.channel(in: [descriptor(3, 0)]) == nil)
    precondition(HFPService.channel(in: [descriptor(3, 31)]) == nil)
    precondition(HFPService.channel(in: [real, descriptor(3, 19)]) == nil)
    print("通过：按 SDP 协议字段选择通道，拒绝缺失、歧义和越界值")

    typealias Event = HFPIndicators.Event
    let startup = ["AT+BRSF=0","AT+CIND=?","AT+CIND?","AT+CMER=3,0,0,1"]
    precondition(HFPIndicators.Command.allCases.map(\.rawValue) == startup)
    let transcript = "+BRSF: 63\r\nOK\r\n+CIND: (\"call\",(0,1)),(\"callsetup\",(0-3)),(\"service\",(0-1)),(\"signal\",(0-5)),(\"roam\",(0,1)),(\"battchg\",(0-5)),(\"callheld\",(0-2))\r\nOK\r\n+CIND: 0,0,1,4,0,5,0\r\nOK\r\nOK\r\n"
    var stream = HFPIndicators()
    let expected: [Event] = [.send(.names), .send(.values), .send(.subscribe), .ready]
    let events = transcript.utf8.flatMap { stream.feed([$0]) }
    precondition(events == expected)
    func feed(_ line: String) -> [Event] { stream.feed(Array((line + "\r\n").utf8)) }
    precondition(feed("+CIEV: 2,1") == [.ring])
    precondition(feed("+CIEV: 2,1\rRING\r\n+CLIP: \"123456789\"").isEmpty)
    precondition(feed("+CIEV: 2,0") == [.end])
    precondition(feed("+CIEV: 2,2\r+CIEV: 2,3\r+CIEV: 2,0").isEmpty)
    precondition(feed("+CIEV: 2,1\r+CIEV: 1,1\r+CIEV: 2,0\r+CIEV: 1,0") == [.ring,.end])
    precondition(feed("+CIEV: 0,1\r+CIEV: 8,1\r+CIEV: bad,2,1").isEmpty)
    precondition(feed("+CIEV: 2,1\rNO CARRIER") == [.ring,.end])
    print("通过：按字节分包、合并回调、来电去重、挂断与手机接听收起、去电不提醒")

    var other = HFPIndicators()
    let reordered = "+BRSF: 0\rOK\r+CIND: (\"service\",(0,1)),(\"call\",(0,1)),(\"callsetup\",(0-3))\rOK\r+CIND: 1,0,1\rOK\rOK\r"
    precondition(other.feed(Array(reordered.utf8)) == expected + [.ring])
    precondition(other.feed(Array("+CIEV: 3,0\r".utf8)) == [.end])
    for invalid in ["OK\r", "ERROR\r", "+BRSF: 3\rOK\r+CIND: (\"call\",(0,1))\rOK\r", String(repeating: "x", count: 2049)] {
        var invalidSession = HFPIndicators()
        precondition(invalidSession.feed(Array(invalid.utf8)).last == .failed)
        precondition(invalidSession.feed(Array(transcript.utf8)).isEmpty)
    }
    print("通过：动态指标顺序、接入时正在响铃、无效握手与超长数据")
}

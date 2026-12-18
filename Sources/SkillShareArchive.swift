import Foundation

// Inspect the received ZIP, since the sharing plan can be collapsed or stale.
// The service fits in a single disk with 32-bit sizes and offsets.
enum SkillShareArchive {
    enum Fault:Error {
        case protectedFile(String), invalidArchive
        var message:String {
            switch self {
            case .protectedFile(let name): return "「\(name)」は鍵らしい名前のため共有できません。"
            case .invalidArchive: return "zip の中身を確認できないため共有できません。"
            }
        }
    }
    static func check(_ data:Data) throws {
        func word(_ i:Int)->Int { Int(data[i]) | (Int(data[i+1]) << 8) }
        func long(_ i:Int)->Int { word(i) | (word(i+2) << 16) }
        func checkName(_ bytes:Data) throws {
            guard let path = String(data:bytes,encoding:.utf8), !path.isEmpty, !path.contains("\0") else { throw Fault.invalidArchive }
            if DocText.secretFile(path) { throw Fault.protectedFile(path) }
        }
        func checkExtras(_ range:Range<Int>) throws {
            var i = range.lowerBound
            while i < range.upperBound {
                guard i+4 <= range.upperBound else { throw Fault.invalidArchive }
                let tag = word(i), next = i + 4 + word(i+2)
                guard next <= range.upperBound, tag != 0x0001 else { throw Fault.invalidArchive }
                if tag == 0x7075 { // Unicode path: version, CRC, alternate UTF-8 name.
                    guard i+9 < next, data[i+4] == 1 else { throw Fault.invalidArchive }
                    try checkName(data[(i+9)..<next])
                }
                i = next
            }
        }
        let start = data.startIndex, last = data.endIndex - 22
        guard last >= start,
              let end = stride(from:last,through:max(start,last-65535),by:-1).first(where:{
                  long($0) == 0x06054b50 && $0 + word($0+20) == last
              }), long(end+4) == 0, word(end+8) == word(end+10), word(end+10) != 0xffff
        else { throw Fault.invalidArchive }
        let directory = start + long(end+16)
        guard directory + long(end+12) == end else { throw Fault.invalidArchive }
        var entry = directory, members:[Range<Int>] = []
        for _ in 0..<word(end+10) {
            guard entry+46 <= end, long(entry) == 0x02014b50, word(entry+34) == 0 else { throw Fault.invalidArchive }
            let flags = word(entry+8), size = long(entry+20), local = start + long(entry+42)
            let name = entry+46, extra = name + word(entry+28), comment = extra + word(entry+30)
            let next = comment + word(entry+32)
            guard next <= end, flags & ~0x80e == 0,
                  local+30 <= directory, long(local) == 0x04034b50,
                  word(local+6) == flags, word(local+8) == word(entry+10)
            else { throw Fault.invalidArchive }
            let file = local+30, fields = file + word(local+26), payload = fields + word(local+28)
            var finish = payload + size
            guard finish <= directory, data[name..<extra] == data[file..<fields] else { throw Fault.invalidArchive }
            try checkName(data[name..<extra])
            try checkExtras(extra..<comment)
            try checkExtras(fields..<payload)
            // CRC and both sizes may follow the compressed data, with or without a signature.
            let metadata = data[(entry+16)..<(entry+28)]
            if flags & 8 != 0 {
                if finish+16 <= directory, long(finish) == 0x08074b50, data[(finish+4)..<(finish+16)] == metadata {
                    finish += 16
                } else {
                    guard finish+12 <= directory, data[finish..<(finish+12)] == metadata else { throw Fault.invalidArchive }
                    finish += 12
                }
            } else if data[(local+14)..<(local+26)] != metadata { throw Fault.invalidArchive }
            members.append(local..<finish)
            entry = next
        }
        // Directory order is independent of physical order. Reject overlaps
        // and unlisted local records, even when all listed names are safe.
        var cursor = start
        for member in members.sorted(by:{ $0.lowerBound < $1.lowerBound }) {
            guard member.lowerBound == cursor else { throw Fault.invalidArchive }
            cursor = member.upperBound
        }
        guard entry == end, cursor == directory else { throw Fault.invalidArchive }
    }
}

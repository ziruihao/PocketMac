import Foundation

/// Helpers for length-prefixed ("hvcC"-style) HEVC elementary streams as
/// produced by VideoToolbox and consumed by `CMSampleBuffer`.
public enum HEVC {
    public enum NALType {
        public static let vps: UInt8 = 32
        public static let sps: UInt8 = 33
        public static let pps: UInt8 = 34
        /// IRAP pictures (BLA, IDR, CRA) are types 16...23.
        public static let irapRange: ClosedRange<UInt8> = 16...23
    }

    public static func nalType(of nalUnit: Data) -> UInt8? {
        guard let first = nalUnit.first else { return nil }
        return (first >> 1) & 0x3F
    }

    public static func isParameterSet(_ nalUnit: Data) -> Bool {
        guard let type = nalType(of: nalUnit) else { return false }
        return type == NALType.vps || type == NALType.sps || type == NALType.pps
    }

    public static func split(lengthPrefixed data: Data, lengthSize: Int = 4) throws -> [Data] {
        guard (1...4).contains(lengthSize) else { throw WireError.invalidValue }
        var units: [Data] = []
        var offset = data.startIndex
        while offset < data.endIndex {
            guard data.endIndex - offset >= lengthSize else { throw WireError.invalidNALStream }
            var length = 0
            for i in 0..<lengthSize { length = length << 8 | Int(data[offset + i]) }
            offset += lengthSize
            guard length > 0, data.endIndex - offset >= length else { throw WireError.invalidNALStream }
            units.append(data.subdata(in: offset..<offset + length))
            offset += length
        }
        return units
    }

    public static func lengthPrefixed(_ nalUnits: [Data]) -> Data {
        var w = ByteWriter(capacity: nalUnits.reduce(0) { $0 + $1.count + 4 })
        for unit in nalUnits {
            w.write(UInt32(unit.count))
            w.writeBytes(unit)
        }
        return w.data
    }

    /// Splits an access unit into its parameter sets (VPS, SPS, PPS order
    /// preserved) and the remaining slice NAL units.
    public static func partition(_ nalUnits: [Data]) -> (parameterSets: [Data], slices: [Data]) {
        var parameterSets: [Data] = []
        var slices: [Data] = []
        for unit in nalUnits {
            if isParameterSet(unit) { parameterSets.append(unit) } else { slices.append(unit) }
        }
        return (parameterSets, slices)
    }

    /// True when the parameter sets include at least one VPS, SPS and PPS,
    /// the minimum `CMVideoFormatDescriptionCreateFromHEVCParameterSets` needs.
    public static func isCompleteParameterSetGroup(_ sets: [Data]) -> Bool {
        let types = Set(sets.compactMap(nalType(of:)))
        return types.isSuperset(of: [NALType.vps, NALType.sps, NALType.pps])
    }
}

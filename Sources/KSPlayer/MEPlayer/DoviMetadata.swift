//
//  DoviMetadata.swift
//  KSPlayer
//
//  Dolby Vision RPU metadata parsing (via libdovi) and the parameters used
//  by the Dolby Vision display-management Metal shaders.
//

import Foundation
#if canImport(libdovi)
import libdovi
#endif

/// The Dolby Vision profile of a track / frame.
public enum DoviProfile: UInt8 {
    /// Single layer, IPT-PQ-c2 colour. Not directly displayable without DM.
    case profile5 = 5
    /// Dual layer (base + enhancement). Base layer is HDR10 compatible.
    case profile7 = 7
    /// Single layer, cross-compatible (8.1 = HDR10, 8.2 = SDR, 8.4 = HLG).
    case profile8 = 8
    case profile4 = 4
    case unknown = 0

    init(guessed: UInt8) {
        self = DoviProfile(rawValue: guessed) ?? .unknown
    }
}

/// Parsed, per-frame Dolby Vision metadata extracted from an HEVC RPU.
///
/// PQ values are normalised to `0...1` (the 12-bit RPU code words divided by
/// 4095). Trim values keep their raw 12-bit form; the shader normalises them.
public struct DoviMetadata {
    public var profile: DoviProfile = .unknown
    /// `true` when the base layer uses full-range (JPEG) signalling.
    public var blFullRange: Bool = false

    // L1 — per-frame luminance statistics (normalised PQ).
    public var minPQ: Float = 0
    public var maxPQ: Float = 1
    public var avgPQ: Float = 0.5

    // Source mastering range from the DM data (normalised PQ).
    public var sourceMinPQ: Float = 0
    public var sourceMaxPQ: Float = 1

    // L2 / L8 — primary trim pass (raw 12-bit code words, 2048 == neutral).
    public var hasTrim: Bool = false
    public var trimSlope: Float = 2048
    public var trimOffset: Float = 2048
    public var trimPower: Float = 2048
    public var trimChromaWeight: Float = 2048
    public var trimSaturationGain: Float = 2048
    public var msWeight: Float = 0

    // L6 — static HDR10 fallback metadata.
    public var maxDisplayMasteringLuminance: UInt16 = 0
    public var minDisplayMasteringLuminance: UInt16 = 0
    public var maxCLL: UInt16 = 0
    public var maxFALL: UInt16 = 0

    public init() {}

    /// Build the uniform consumed by the Dolby Vision Metal shaders.
    /// - Parameter targetNits: peak luminance of the output display.
    func toneMapParameters(targetNits: Double) -> DoviToneMapParameters {
        var params = DoviToneMapParameters()
        params.profile = UInt32(profile.rawValue)
        params.hasTrim = hasTrim ? 1 : 0
        params.srcMinPQ = max(minPQ, sourceMinPQ)
        params.srcMaxPQ = min(max(maxPQ, 0.0001), 1)
        params.srcAvgPQ = avgPQ
        params.dstMinPQ = 0
        params.dstMaxPQ = Float(DoviMetadata.pqEncode(nits: targetNits))
        params.trimSlope = trimSlope
        params.trimOffset = trimOffset
        params.trimPower = trimPower
        params.trimChromaWeight = trimChromaWeight
        params.trimSaturationGain = trimSaturationGain
        params.msWeight = msWeight
        return params
    }

    /// SMPTE ST 2084 (PQ) OETF — maps absolute luminance (cd/m²) to a
    /// normalised `0...1` PQ signal.
    static func pqEncode(nits: Double) -> Double {
        let y = min(max(nits / 10000, 0), 1)
        let m1 = 2610.0 / 16384
        let m2 = 2523.0 / 4096 * 128
        let c1 = 3424.0 / 4096
        let c2 = 2413.0 / 4096 * 32
        let c3 = 2392.0 / 4096 * 32
        let ym1 = pow(y, m1)
        return pow((c1 + c2 * ym1) / (1 + c3 * ym1), m2)
    }
}

/// Layout-compatible mirror of the `DoviToneMapParameters` struct declared in
/// `Shaders.metal`. All members are 4 bytes so the two layouts stay identical.
struct DoviToneMapParameters {
    var profile: UInt32 = 0
    var hasTrim: UInt32 = 0
    var srcMinPQ: Float = 0
    var srcMaxPQ: Float = 1
    var srcAvgPQ: Float = 0.5
    var dstMinPQ: Float = 0
    var dstMaxPQ: Float = 1
    var trimSlope: Float = 2048
    var trimOffset: Float = 2048
    var trimPower: Float = 2048
    var trimChromaWeight: Float = 2048
    var trimSaturationGain: Float = 2048
    var msWeight: Float = 0
    var reserved: Float = 0
}

#if canImport(libdovi)
/// Parses raw Dolby Vision RPU byte buffers using libdovi.
enum DoviRPUParser {
    /// Parse an RPU buffer (as delivered by FFmpeg's `AV_FRAME_DATA_DOVI_RPU_BUFFER`).
    ///
    /// FFmpeg keeps the NAL emulation-prevention bytes intact, so the UNSPEC-62
    /// parser is tried first; the raw RPU parser is used as a fallback.
    static func parse(buffer: UnsafePointer<UInt8>, size: Int) -> DoviMetadata? {
        guard size > 0 else { return nil }
        if let result = extract(opaque: dovi_parse_unspec62_nalu(buffer, size)) {
            return result
        }
        return extract(opaque: dovi_parse_rpu(buffer, size))
    }

    /// Reads metadata out of a parsed RPU and frees it. libdovi always returns
    /// a valid opaque pointer that must be freed even when parsing failed.
    private static func extract(opaque: OpaquePointer?) -> DoviMetadata? {
        guard let opaque else { return nil }
        defer { dovi_rpu_free(opaque) }
        guard dovi_rpu_get_error(opaque) == nil else { return nil }
        return metadata(from: opaque)
    }

    private static func metadata(from opaque: OpaquePointer) -> DoviMetadata? {
        var result = DoviMetadata()

        if let header = dovi_rpu_get_header(opaque) {
            result.profile = DoviProfile(guessed: header.pointee.guessed_profile)
            result.blFullRange = header.pointee.bl_video_full_range_flag
            dovi_rpu_free_header(header)
        }

        guard let dm = dovi_rpu_get_vdr_dm_data(opaque) else {
            // No DM data: still useful to know the profile.
            return result.profile == .unknown ? nil : result
        }
        defer { dovi_rpu_free_vdr_dm_data(dm) }

        result.sourceMinPQ = Float(dm.pointee.source_min_pq) / 4095
        result.sourceMaxPQ = Float(dm.pointee.source_max_pq) / 4095

        let data = dm.pointee.dm_data
        if let level1 = data.level1 {
            result.minPQ = Float(level1.pointee.min_pq) / 4095
            result.maxPQ = Float(level1.pointee.max_pq) / 4095
            result.avgPQ = Float(level1.pointee.avg_pq) / 4095
        }
        if let level6 = data.level6 {
            result.maxDisplayMasteringLuminance = level6.pointee.max_display_mastering_luminance
            result.minDisplayMasteringLuminance = level6.pointee.min_display_mastering_luminance
            result.maxCLL = level6.pointee.max_content_light_level
            result.maxFALL = level6.pointee.max_frame_average_light_level
        }
        // CMv4.0 L8 trims take precedence; otherwise fall back to CMv2.9 L2.
        if data.level8.len > 0, let first = data.level8.list?.pointee {
            result.hasTrim = true
            result.trimSlope = Float(first.pointee.trim_slope)
            result.trimOffset = Float(first.pointee.trim_offset)
            result.trimPower = Float(first.pointee.trim_power)
            result.trimChromaWeight = Float(first.pointee.trim_chroma_weight)
            result.trimSaturationGain = Float(first.pointee.trim_saturation_gain)
            result.msWeight = Float(first.pointee.ms_weight)
        } else if data.level2.len > 0, let first = data.level2.list?.pointee {
            result.hasTrim = true
            result.trimSlope = Float(first.pointee.trim_slope)
            result.trimOffset = Float(first.pointee.trim_offset)
            result.trimPower = Float(first.pointee.trim_power)
            result.trimChromaWeight = Float(first.pointee.trim_chroma_weight)
            result.trimSaturationGain = Float(first.pointee.trim_saturation_gain)
            result.msWeight = Float(first.pointee.ms_weight)
        }
        return result
    }
}
#endif

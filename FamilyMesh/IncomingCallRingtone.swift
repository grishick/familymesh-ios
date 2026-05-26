import Foundation

/// Incoming call ringtone selection (same ids as desktop/Android).
enum IncomingCallRingtone {
    static let userDefaultsKey = "incoming_call_ringtone_id"

    static let allIds: [String] = [
        "silent",
        "classic",
        "harbor_swing",
        "high_street_jump",
        "soundreality_phone",
        "pack_023",
        "pack_029",
        "pack_030",
        "pack_031",
        "pack_037",
        "pack_088",
        "pack_091",
        "clean_mobile_tone_454836",
        "cutilatk_ringtone_4_387502",
        "liecio_classic_ring",
        "midnight_on_the_ballroom_floor",
        "tomcat_night_out",
    ]

    static func normalize(_ raw: String?) -> String {
        let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if allIds.contains(t) { return t }
        return "classic"
    }

    /// Resource filename in the app bundle for CallKit; `nil` = system default ring.
    static func callKitBundleSoundFileName(for id: String) -> String? {
        switch normalize(id) {
        case "silent":
            return "silent_ring.wav"
        case "classic":
            return nil
        case "harbor_swing":
            return "harbor_swing.mp3"
        case "high_street_jump":
            return "high_street_jump.mp3"
        case "soundreality_phone":
            return "soundreality_phone.mp3"
        case "pack_023":
            return "pack_023.mp3"
        case "pack_029":
            return "pack_029.mp3"
        case "pack_030":
            return "pack_030.mp3"
        case "pack_031":
            return "pack_031.mp3"
        case "pack_037":
            return "pack_037.mp3"
        case "pack_088":
            return "pack_088.mp3"
        case "pack_091":
            return "pack_091.mp3"
        case "clean_mobile_tone_454836":
            return "clean_mobile_tone_454836.mp3"
        case "cutilatk_ringtone_4_387502":
            return "cutilatk_ringtone_4_387502.mp3"
        case "liecio_classic_ring":
            return "liecio_classic_ring.mp3"
        case "midnight_on_the_ballroom_floor":
            return "midnight_on_the_ballroom_floor.mp3"
        case "tomcat_night_out":
            return "tomcat_night_out.mp3"
        default:
            return nil
        }
    }

    static func localizationKey(for id: String) -> String {
        switch normalize(id) {
        case "silent": return "ringtone_silent"
        case "classic": return "ringtone_classic"
        case "harbor_swing": return "ringtone_harbor_swing"
        case "high_street_jump": return "ringtone_high_street_jump"
        case "soundreality_phone": return "ringtone_soundreality_phone"
        case "pack_023": return "ringtone_pack_023"
        case "pack_029": return "ringtone_pack_029"
        case "pack_030": return "ringtone_pack_030"
        case "pack_031": return "ringtone_pack_031"
        case "pack_037": return "ringtone_pack_037"
        case "pack_088": return "ringtone_pack_088"
        case "pack_091": return "ringtone_pack_091"
        case "clean_mobile_tone_454836": return "ringtone_clean_mobile_tone_454836"
        case "cutilatk_ringtone_4_387502": return "ringtone_cutilatk_ringtone_4_387502"
        case "liecio_classic_ring": return "ringtone_liecio_classic_ring"
        case "midnight_on_the_ballroom_floor": return "ringtone_midnight_on_the_ballroom_floor"
        case "tomcat_night_out": return "ringtone_tomcat_night_out"
        default: return "ringtone_classic"
        }
    }
}

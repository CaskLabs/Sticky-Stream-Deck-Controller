import SwiftUI

enum SeeedTheme {
    // Official Seeed Studio Brand Colors
    static let seeedGreen = Color(red: 143 / 255, green: 195 / 255, blue: 31 / 255) // #8FC31F
    static let seeedBlue  = Color(red: 0 / 255,   green: 58 / 255,  blue: 74 / 255) // #003A4A

    // Dark Theme Surfaces (Deep Teal-Obsidian)
    static let bgWindow     = Color(red: 9 / 255,  green: 18 / 255, blue: 23 / 255) // #091217
    static let bgHeader     = Color(red: 13 / 255, green: 26 / 255, blue: 33 / 255) // #0D1A21
    static let bgSidebar    = Color(red: 13 / 255, green: 26 / 255, blue: 33 / 255) // #0D1A21
    static let bgCard       = Color(red: 17 / 255, green: 35 / 255, blue: 45 / 255) // #11232D
    static let bgCardHover  = Color(red: 23 / 255, green: 48 / 255, blue: 61 / 255) // #17303D
    static let bgCardActive = seeedBlue
    static let bgInput      = Color(red: 10 / 255, green: 21 / 255, blue: 27 / 255) // #0A151B

    // Borders
    static let borderCard   = Color(red: 25 / 255, green: 54 / 255, blue: 69 / 255) // #193645
    static let borderSubtle = Color(red: 20 / 255, green: 43 / 255, blue: 55 / 255) // #142B37
    static let borderInput  = Color(red: 29 / 255, green: 60 / 255, blue: 77 / 255) // #1D3C4D

    // Typography & Accents
    static let textPrimary   = Color(red: 248 / 255, green: 250 / 255, blue: 252 / 255) // #F8FAFC
    static let textSecondary = Color(red: 156 / 255, green: 185 / 255, blue: 196 / 255) // #9CB9C4
    static let textMuted     = Color(red: 93 / 255,  green: 127 / 255, blue: 141 / 255) // #5D7F8D
    static let accentSky     = Color(red: 14 / 255,  green: 165 / 255, blue: 233 / 255) // #0EA5E9
    static let accentAmber   = Color(red: 245 / 255, green: 158 / 255, blue: 11 / 255)  // #F59E0B
    static let accentRose    = Color(red: 244 / 255, green: 63 / 255,  blue: 94 / 255)  // #F43F5E
    static let accentPurple  = Color(red: 168 / 255, green: 85 / 255,  blue: 247 / 255) // #A855F7
    static let deepInk       = Color(red: 0 / 255,   green: 38 / 255,  blue: 48 / 255)  // #002630
}

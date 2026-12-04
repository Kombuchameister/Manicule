import Foundation

/// Whether this build offers the features that send notes to an AI model: the live assistant, Ask Your Notes, Maths to
/// TeX and their settings. The Mac build has none of them. It is signed without a provisioning profile so that it
/// never expires (a free developer team's profiles last 7 days), and without one the keychain that keeps the API keys
/// refuses the app.
enum AIFeatures {
    static var areAvailable: Bool { !Device.isMac }
}

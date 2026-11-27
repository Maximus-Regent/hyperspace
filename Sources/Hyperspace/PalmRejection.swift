/// Which trackpad contacts are fingers that can make a swipe.
///
/// A palm that rests on the trackpad while three or four fingers swipe used to count as one more finger:
/// five contacts, and the swipe was cancelled. A resting thumb did the same to a four-finger swipe.
///
/// The trackpad driver already says which part of the hand a contact is (`code`): 1 is the thumb, 2 to 5 are
/// the fingers, and higher numbers are a palm or something else. It also reports the contact as an
/// ellipse, in millimetres. Measured on a MacBook Pro trackpad:
/// - fingertips: 6.5 to 10 by 6 to 9 mm, nearly round (ratio 1.1 to 1.2), codes 0 (just landed), 2 and 3;
/// - a resting palm: 12.3 to 13.6 by 4.8 to 5.5 mm, long (ratio 2.5), codes 6 and 10, still, at the edge.
///
/// A contact is a palm when the driver says so and the shape agrees, or when the shape alone leaves no
/// doubt. One signal alone is not enough to drop a contact the driver might have classified late or wrong.
enum PalmRejection {
    /// The shortest major axis, in millimetres, of a contact that can be a palm. Fingertips stay under 10.
    static let palmMajorAxis: Float = 11
    /// A contact this long and this narrow is not a fingertip, whatever the driver says.
    static let elongatedMajorAxis: Float = 12
    static let elongatedRatio: Float = 2.0
    /// Larger than any fingertip in any direction: the heel of the hand, or a flat palm.
    static let hugeMajorAxis: Float = 18

    enum Kind {
        case finger, thumb, palm
    }

    static func classify(code: Int32, majorAxis: Float, minorAxis: Float) -> Kind {
        let ratio = minorAxis > 0.1 ? majorAxis / minorAxis : 1
        if majorAxis >= hugeMajorAxis { return .palm }
        if majorAxis >= elongatedMajorAxis, ratio >= elongatedRatio { return .palm }
        if code >= 6, majorAxis >= palmMajorAxis || ratio >= 1.6 { return .palm }
        return code == 1 ? .thumb : .finger
    }
}

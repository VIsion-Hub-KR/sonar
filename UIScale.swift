import SwiftUI

private struct LectureUIScaleKey: EnvironmentKey { static let defaultValue: CGFloat = 1 }
extension EnvironmentValues {
    var lectureUIScale: CGFloat {
        get { self[LectureUIScaleKey.self] }
        set { self[LectureUIScaleKey.self] = newValue }
    }
}

// Reflow at real point sizes. A scaleEffect would stretch WebKit/NSTextView
// backing surfaces and blur their glyphs, especially at fractional zoom levels.
struct LectureZoomCanvas<Content: View>: View {
    let scale: CGFloat
    @ViewBuilder let content: () -> Content
    var body: some View {
        GeometryReader { viewport in
            ScrollView([.horizontal, .vertical]) {
                content()
                    .environment(\.lectureUIScale, scale)
                    .font(.system(size: 13*scale))
                    .frame(width: max(850*scale, viewport.size.width), height: max(520*scale, viewport.size.height))
            }.frame(width: viewport.size.width, height: viewport.size.height)
        }
    }
}

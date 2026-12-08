import SwiftUI

/// 单色品牌标志（模板渲染），颜色跟随主题文字色，深浅主题下都清晰。
struct BrandLogoView: View {
    let size: CGFloat
    var tint: Color = .primary

    var body: some View {
        Image("BrandLogoMonochrome")
            .renderingMode(.template)
            .resizable()
            .interpolation(.high)
            .antialiased(true)
            .scaledToFit()
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .accessibilityLabel("一念品牌标志")
    }
}

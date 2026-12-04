// Draws the title card that opens the feature images: Mixer's icon, its name and a tagline on a deep purple
// background (darker than the icon, so the icon stands out). 1200 x 1600, same size as the framed screenshots.
//
//   xcrun --sdk macosx clang -fobjc-arc art/title.m -o /tmp/mixer-title -framework Foundation -framework CoreGraphics \
//         -framework CoreText -framework ImageIO -framework UniformTypeIdentifiers
//   /tmp/mixer-title art/large.png reddit-images/0-mixer.png
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static CGFloat drawText(CGContextRef c, NSString *text, CGFloat size, CTFontUIFontType type, CGFloat alpha, CGFloat centerX, CGFloat topY, CGFloat width) {
    CTFontRef font = CTFontCreateUIFontForLanguage(type, size, NULL);
    CTTextAlignment align = kCTTextAlignmentCenter;
    CTParagraphStyleSetting set = {kCTParagraphStyleSpecifierAlignment, sizeof align, &align};
    NSAttributedString *s = [[NSAttributedString alloc] initWithString:text attributes:@{
        (id)kCTFontAttributeName: (__bridge id)font,
        (id)kCTForegroundColorAttributeName: (__bridge id)CGColorCreateGenericRGB(1, 1, 1, alpha),
        (id)kCTParagraphStyleAttributeName: (__bridge id)CTParagraphStyleCreate(&set, 1)}];
    CTFramesetterRef fs = CTFramesetterCreateWithAttributedString((CFAttributedStringRef)s);
    CGSize fit = CTFramesetterSuggestFrameSizeWithConstraints(fs, CFRangeMake(0, 0), NULL, CGSizeMake(width, CGFLOAT_MAX), NULL);
    CGPathRef path = CGPathCreateWithRect(CGRectMake(centerX - width / 2, topY - fit.height, width, fit.height), NULL);
    CTFrameDraw(CTFramesetterCreateFrame(fs, CFRangeMake(0, 0), path, NULL), c);
    return topY - fit.height;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) { fprintf(stderr, "usage: title <icon.png> <out.png>\n"); return 1; }
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(argv[1])], NULL);
        CGImageRef icon = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
        if (!icon) return 1;
        CGFloat W = 1200, H = 1600;
        CGColorSpaceRef sp = CGColorSpaceCreateDeviceRGB();
        CGContextRef c = CGBitmapContextCreate(NULL, W, H, 8, 0, sp, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGFloat col[8] = {0.20, 0.08, 0.40, 1, 0.07, 0.02, 0.16, 1};
        CGContextDrawLinearGradient(c, CGGradientCreateWithColorComponents(sp, col, NULL, 2), CGPointMake(0, H), CGPointMake(W, 0), 0);
        // a soft purple glow behind the icon
        CGFloat glow[8] = {0.62, 0.36, 1.0, 0.45, 0.62, 0.36, 1.0, 0};
        CGPoint mid = CGPointMake(W / 2, H * 0.62);
        CGContextDrawRadialGradient(c, CGGradientCreateWithColorComponents(sp, glow, NULL, 2), mid, 0, mid, 520, 0);
        CGFloat s = 440;
        CGRect r = CGRectMake(mid.x - s / 2, mid.y - s / 2, s, s);
        CGContextSaveGState(c);
        CGContextSetShadowWithColor(c, CGSizeMake(0, -18), 50, CGColorCreateGenericRGB(0, 0, 0, 0.45));
        CGContextDrawImage(c, r, icon);
        CGContextRestoreGState(c);
        CGFloat y = r.origin.y - 70;
        y = drawText(c, @"Mixer", 150, kCTFontUIFontEmphasizedSystem, 1, W / 2, y, W - 120);
        y = drawText(c, @"Play apps at the same time, each with its own player and volume, right in Control Center.", 44, kCTFontUIFontSystem, 0.88, W / 2, y - 30, W - 220);
        drawText(c, @"iOS 14 and later  ·  Rootless, rootful and roothide", 30, kCTFontUIFontSystem, 0.6, W / 2, 110, W - 160);
        CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(argv[2])], (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
        CGImageDestinationAddImage(d, CGBitmapContextCreateImage(c), NULL);
        return CGImageDestinationFinalize(d) ? 0 : 1;
    }
}

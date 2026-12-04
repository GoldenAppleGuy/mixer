// Frames screenshots into feature images: Mixer's purple gradient, a title and a line of text, and the
// screenshot with rounded corners and a soft shadow. 1200 x 1600 (3:4), sized for Reddit and the README.
//
//   xcrun --sdk macosx clang -fobjc-arc art/frame.m -o /tmp/mixer-frame -framework Foundation -framework CoreGraphics \
//         -framework CoreText -framework ImageIO -framework UniformTypeIdentifiers
//   /tmp/mixer-frame <screenshot.png> <out.png> "Title" "Subtitle"
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static void drawText(CGContextRef c, NSString *text, CGFloat size, BOOL bold, CGFloat alpha, CGFloat centerX, CGFloat topY, CGFloat width) {
    CTFontRef font = CTFontCreateUIFontForLanguage(bold ? kCTFontUIFontEmphasizedSystem : kCTFontUIFontSystem, size, NULL);
    CGColorRef color = CGColorCreateGenericRGB(1, 1, 1, alpha);
    CTTextAlignment align = kCTTextAlignmentCenter;
    CTParagraphStyleSetting set = {kCTParagraphStyleSpecifierAlignment, sizeof align, &align};
    CTParagraphStyleRef para = CTParagraphStyleCreate(&set, 1);
    NSAttributedString *s = [[NSAttributedString alloc] initWithString:text attributes:@{
        (id)kCTFontAttributeName: (__bridge id)font, (id)kCTForegroundColorAttributeName: (__bridge id)color,
        (id)kCTParagraphStyleAttributeName: (__bridge id)para}];
    CTFramesetterRef fs = CTFramesetterCreateWithAttributedString((CFAttributedStringRef)s);
    CGSize fit = CTFramesetterSuggestFrameSizeWithConstraints(fs, CFRangeMake(0, 0), NULL, CGSizeMake(width, CGFLOAT_MAX), NULL);
    CGPathRef path = CGPathCreateWithRect(CGRectMake(centerX - width / 2, topY - fit.height, width, fit.height), NULL);
    CTFrameDraw(CTFramesetterCreateFrame(fs, CFRangeMake(0, 0), path, NULL), c);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 5) { fprintf(stderr, "usage: frame <shot> <out> <title> <subtitle>\n"); return 1; }
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(argv[1])], NULL);
        CGImageRef shot = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
        if (!shot) { fprintf(stderr, "can't read %s\n", argv[1]); return 1; }
        CGFloat W = 1200, H = 1600;
        CGColorSpaceRef sp = CGColorSpaceCreateDeviceRGB();
        CGContextRef c = CGBitmapContextCreate(NULL, W, H, 8, 0, sp, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGFloat col[8] = {0.70, 0.45, 1.00, 1, 0.40, 0.16, 0.84, 1};
        CGContextDrawLinearGradient(c, CGGradientCreateWithColorComponents(sp, col, NULL, 2), CGPointMake(0, H), CGPointMake(W, 0), 0);
        drawText(c, @(argv[3]), 64, YES, 1, W / 2, H - 70, W - 140);
        drawText(c, @(argv[4]), 34, NO, 0.85, W / 2, H - 165, W - 200);
        // the screenshot: as tall as fits below the text, with the phone's own corner shape
        CGFloat sw = CGImageGetWidth(shot), sh = CGImageGetHeight(shot);
        CGFloat h = H - 300, w = h * sw / sh, x = (W - w) / 2, y = 40;
        CGRect r = CGRectMake(x, y, w, h);
        CGPathRef shape = CGPathCreateWithRoundedRect(r, w * 0.12, w * 0.12, NULL);
        CGContextSaveGState(c);
        CGContextSetShadowWithColor(c, CGSizeMake(0, -14), 40, CGColorCreateGenericRGB(0.12, 0.02, 0.30, 0.5));
        CGContextSetRGBFillColor(c, 0, 0, 0, 1);
        CGContextAddPath(c, shape); CGContextFillPath(c);
        CGContextRestoreGState(c);
        CGContextSaveGState(c);
        CGContextAddPath(c, shape); CGContextClip(c);
        CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
        CGContextDrawImage(c, r, shot);
        CGContextRestoreGState(c);
        CGContextSetRGBStrokeColor(c, 1, 1, 1, 0.25); CGContextSetLineWidth(c, 3);
        CGContextAddPath(c, shape); CGContextStrokePath(c);
        CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(argv[2])], (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
        CGImageDestinationAddImage(d, CGBitmapContextCreateImage(c), NULL);
        return CGImageDestinationFinalize(d) ? 0 : 1;
    }
}

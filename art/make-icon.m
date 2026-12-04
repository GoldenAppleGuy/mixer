// Draws Mixer's icon: three fader knobs on faint slider tracks, joined into an M, on a rounded purple square.
// Same look as the other GoldenAppleGuy tweaks (corner 22.5%, light-to-deep diagonal gradient, white glyph).
//
//   clang -fobjc-arc art/make-icon.m -o /tmp/mixer-icon -framework Foundation -framework CoreGraphics \
//         -framework ImageIO -framework UniformTypeIdentifiers && /tmp/mixer-icon art
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static void Draw(int size, BOOL rounded, BOOL faders, NSString *path) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, size, size, 8, 0, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGFloat s = size;
    // background: rounded square (or the full square for app-style masks), lavender-purple to deep violet
    CGPathRef shape = rounded ? CGPathCreateWithRoundedRect(CGRectMake(0, 0, s, s), s * 0.225, s * 0.225, NULL)
                              : CGPathCreateWithRect(CGRectMake(0, 0, s, s), NULL);
    CGContextAddPath(ctx, shape);
    CGContextClip(ctx);
    CGFloat colors[8] = {0.70, 0.45, 1.00, 1.0,   0.40, 0.16, 0.84, 1.0};
    CGGradientRef gradient = CGGradientCreateWithColorComponents(space, colors, NULL, 2);
    CGContextDrawLinearGradient(ctx, gradient, CGPointMake(0, s), CGPointMake(s, 0), 0);
    if (faders) {
        // Mixer Volumes: three plain faders at different levels, filled below each knob
        CGFloat fx[3] = {0.29, 0.50, 0.71}, fl[3] = {0.40, 0.70, 0.28}, fb = s * 0.22, ft = s * 0.78, kw = s * 0.19, kh = s * 0.10;
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetLineWidth(ctx, s * 0.075);
        for (int i = 0; i < 3; i++) {
            CGFloat x = s * fx[i], y = fb + (ft - fb) * fl[i];
            CGContextSetRGBStrokeColor(ctx, 1, 1, 1, 0.30);
            CGContextMoveToPoint(ctx, x, fb); CGContextAddLineToPoint(ctx, x, ft); CGContextStrokePath(ctx);
            CGContextSetRGBStrokeColor(ctx, 1, 1, 1, 0.9);
            CGContextMoveToPoint(ctx, x, fb); CGContextAddLineToPoint(ctx, x, y); CGContextStrokePath(ctx);
            CGPathRef knob = CGPathCreateWithRoundedRect(CGRectMake(x - kw / 2, y - kh / 2, kw, kh), kh / 2, kh / 2, NULL);
            CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
            CGContextAddPath(ctx, knob); CGContextFillPath(ctx);
        }
    } else {
    // three faders whose knobs spell an M: the outer two at the top, the middle one low, joined by one white line
    // that starts and ends at the bottom corners
    CGFloat xs[3] = {0.25, 0.50, 0.75};
    CGFloat levels[3] = {1.0, 0.42, 1.0};            // knob centre, as a share of the track from the bottom
    CGFloat bottom = s * 0.22, top = s * 0.80;
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineWidth(ctx, s * 0.05);
    CGContextSetRGBStrokeColor(ctx, 1, 1, 1, 0.28);
    for (int i = 0; i < 3; i++) {
        CGContextMoveToPoint(ctx, s * xs[i], bottom); CGContextAddLineToPoint(ctx, s * xs[i], top); CGContextStrokePath(ctx);
    }
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetLineWidth(ctx, s * 0.075);
    CGContextSetRGBStrokeColor(ctx, 1, 1, 1, 1);
    CGContextMoveToPoint(ctx, s * 0.13, bottom);
    for (int i = 0; i < 3; i++) CGContextAddLineToPoint(ctx, s * xs[i], bottom + (top - bottom) * levels[i]);
    CGContextAddLineToPoint(ctx, s * 0.87, bottom);
    CGContextStrokePath(ctx);
    for (int i = 0; i < 3; i++) {
        CGFloat x = s * xs[i], y = bottom + (top - bottom) * levels[i], k = s * 0.15, d = s * 0.06;
        CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
        CGContextFillEllipseInRect(ctx, CGRectMake(x - k / 2, y - k / 2, k, k));
        CGContextSetRGBFillColor(ctx, 0.48, 0.24, 0.90, 1);
        CGContextFillEllipseInRect(ctx, CGRectMake(x - d / 2, y - d / 2, d, d));
    }
    }
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
    CGImageDestinationAddImage(dest, image, NULL);
    CGImageDestinationFinalize(dest);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *dir = argc > 1 ? @(argv[1]) : @".";
        NSString *(^at)(NSString *) = ^(NSString *n) { return [dir stringByAppendingPathComponent:n]; };
        Draw(29, YES, NO, at(@"icon.png"));
        Draw(58, YES, NO, at(@"icon@2x.png"));
        Draw(87, YES, NO, at(@"icon@3x.png"));
        Draw(128, YES, NO, at(@"repo.png"));
        Draw(1024, YES, NO, at(@"large.png"));
        Draw(1024, NO, NO, at(@"square.png"));
        // Settings > Control Center icons: Mixer Player uses the logo, Mixer Volumes the plain faders
        Draw(29, YES, YES, at(@"volumes.png"));
        Draw(58, YES, YES, at(@"volumes@2x.png"));
        Draw(87, YES, YES, at(@"volumes@3x.png"));
    }
    return 0;
}

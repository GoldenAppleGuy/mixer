// Settings > Control Center icons for the three output volume modules: the Mixer purple square (same as
// make-icon.m) with a white SF Symbol. Output Volume: a speaker; iPhone Speaker Volume: an iPhone; Main Output
// Volume: headphones.
//
//   clang -fobjc-arc art/make-output-icons.m -o /tmp/ov-icons -framework AppKit && /tmp/ov-icons outputmodule
#import <AppKit/AppKit.h>

static void Draw(int size, NSString *symbol, NSString *path) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:size pixelsHigh:size bitsPerSample:8
                                                                samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    CGFloat s = size;
    CGPathRef shape = CGPathCreateWithRoundedRect(CGRectMake(0, 0, s, s), s * 0.225, s * 0.225, NULL);
    CGContextAddPath(ctx, shape);
    CGContextClip(ctx);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGFloat colors[8] = {0.70, 0.45, 1.00, 1.0,   0.40, 0.16, 0.84, 1.0};
    CGGradientRef gradient = CGGradientCreateWithColorComponents(space, colors, NULL, 2);
    CGContextDrawLinearGradient(ctx, gradient, CGPointMake(0, s), CGPointMake(s, 0), 0);
    NSImageSymbolConfiguration *cfg = [[NSImageSymbolConfiguration configurationWithPointSize:s * 0.5 weight:NSFontWeightSemibold]
                                       configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithHierarchicalColor:NSColor.whiteColor]];
    NSImage *img = [[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
    if (!img) { fprintf(stderr, "no symbol %s\n", symbol.UTF8String); exit(1); }
    NSSize z = img.size;
    CGFloat k = MIN(s * 0.62 / z.width, s * 0.62 / z.height); // fit inside 62% of the square
    NSRect r = NSMakeRect((s - z.width * k) / 2, (s - z.height * k) / 2, z.width * k, z.height * k);
    [img drawInRect:r];
    [NSGraphicsContext restoreGraphicsState];
    [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *dir = argc > 1 ? @(argv[1]) : @"outputmodule";
        NSDictionary *bundles = @{@"Resources": @"speaker.wave.2.fill", @"ResSpeaker": @"iphone", @"ResRoute": @"headphones"};
        for (NSString *b in bundles) {
            NSString *d = [dir stringByAppendingPathComponent:b];
            Draw(29, bundles[b], [d stringByAppendingPathComponent:@"SettingsIcon.png"]);
            Draw(58, bundles[b], [d stringByAppendingPathComponent:@"SettingsIcon@2x.png"]);
            Draw(87, bundles[b], [d stringByAppendingPathComponent:@"SettingsIcon@3x.png"]);
        }
    }
    return 0;
}

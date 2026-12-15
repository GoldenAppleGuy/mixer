// The phone's output's battery levels (AirPods: left, right, case; other headphones: one level), published by
// SpringBoard as one notify state so the in-app output card can show them (apps can't read them themselves).
// State: left | right << 8 | case << 16 | single << 24, each a percentage plus 1 (0 = not known).
#pragma once
#import <Foundation/Foundation.h>
#define MXBATTERYNOTE "com.goldenappleguy.mixer.route.battery"

static __attribute__((unused)) NSString *mxBatteryText(uint64_t state) {
    NSString *(^pct)(int) = ^NSString *(int shift) {
        unsigned v = (unsigned)((state >> shift) & 0xff);
        return v ? [NSString stringWithFormat:@"%u%%", v - 1] : nil;
    };
    NSString *l = pct(0), *r = pct(8), *c = pct(16), *one = pct(24);
    NSMutableArray *parts = [NSMutableArray array];
    if (l && r) [parts addObject:[NSString stringWithFormat:@"L: %@  R: %@", l, r]];
    else if (l) [parts addObject:[@"L: " stringByAppendingString:l]];
    else if (r) [parts addObject:[@"R: " stringByAppendingString:r]];
    else if (one) [parts addObject:[@"Battery: " stringByAppendingString:one]];
    if (c) [parts addObject:[@"Case: " stringByAppendingString:c]];
    return parts.count ? [parts componentsJoinedByString:@"  "] : nil;
}

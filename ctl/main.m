// mixerctl: Mixer's command line, used by its RemoteCompanion add-on. It hands the words to Mixer in
// SpringBoard (a request file plus a notification) and prints the answer. Runs as mobile.
//
//   mixerctl volume <app> <0-200|up|down|mute|unmute> | volume reset   (above 100 needs Volume Boost on)
//   mixerctl boost [100-200|off|status]                  (master boost, iOS 17+; needs Volume Boost on)
//   mixerctl eq [on|off|toggle|status] | eq preset <name> | eq band <1-10|Hz> <dB> | eq reset   (equalizer, iOS 17+)
//   mixerctl play|pause|toggle|next|previous [app]
//   mixerctl hide|unhide <app>
//   mixerctl mixing [on|off|toggle]       mixerctl mix [all|chosen]       mixerctl web [app|chosen|never]
//   mixerctl enabled [on|off|toggle]      mixerctl status | playing | last
#import <Foundation/Foundation.h>
#include <notify.h>
#include <unistd.h>

#define CMDDIR "/var/mobile/Library/Caches/com.goldenappleguy.mixer/cmd"

int main(int argc, char **argv) {
    @autoreleasepool {
        NSMutableArray *args = [NSMutableArray array];
        for (int i = 1; i < argc; i++) {
            // RemoteCompanion passes "{input}" as one argument: split it into words
            for (NSString *w in [@(argv[i]) componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet])
                if (w.length) [args addObject:w];
        }
        if (!args.count) args = [@[@"status"] mutableCopy];
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:@CMDDIR withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *rid = [NSString stringWithFormat:@"%d-%u", getpid(), arc4random()];
        NSString *req = [@CMDDIR stringByAppendingFormat:@"/%@.plist", rid];
        NSString *rep = [@CMDDIR stringByAppendingFormat:@"/%@.reply.plist", rid];
        if (![@{@"args": args} writeToFile:req atomically:YES]) { fprintf(stderr, "mixerctl: can't write %s\n", req.UTF8String); return 3; }
        notify_post("com.goldenappleguy.mixer/cmd");
        for (int i = 0; i < 100; i++) { // 5 s
            usleep(50000);
            NSDictionary *r = [NSDictionary dictionaryWithContentsOfFile:rep];
            if (!r) continue;
            [fm removeItemAtPath:rep error:nil];
            int code = [r[@"code"] intValue];
            NSString *out = r[@"out"] ?: @"";
            fprintf(code ? stderr : stdout, "%s\n", out.UTF8String);
            return code;
        }
        [fm removeItemAtPath:req error:nil];
        fprintf(stderr, "Mixer didn't answer. Is it installed and on?\n");
        return 2;
    }
}

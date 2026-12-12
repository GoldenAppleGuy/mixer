// Play and Pause All for headphones. A play/pause press on AirPods or other Bluetooth headphones (AVRCP),
// a wired headset button (HID) or an accessory reaches mediaremoted directly, never SpringBoard, and goes
// to the Now Playing app alone. This part only tells SpringBoard about the press; the command itself goes
// on unchanged, so a press works exactly as before if SpringBoard does nothing. SpringBoard (Tweak.x,
// msHeadsetPress) checks the setting and plays or pauses the other apps.
#import <Foundation/Foundation.h>
#include <notify.h>

@interface MRDRemoteControlCommand : NSObject
@property (nonatomic, readonly) unsigned int commandType;
- (BOOL)isAVRCPCommand;
- (BOOL)originatedFromAccessory;
- (BOOL)originatedFromHID;
@end

static void mhNotify(id command) {
    @try {
        if (![command respondsToSelector:@selector(commandType)]) return;
        unsigned int type = [(MRDRemoteControlCommand *)command commandType];
        if (type > 2) return; // play 0, pause 1, toggle 2
        BOOL avrcp = [command respondsToSelector:@selector(isAVRCPCommand)] && [command isAVRCPCommand];
        BOOL accessory = [command respondsToSelector:@selector(originatedFromAccessory)] && [command originatedFromAccessory];
        BOOL hid = [command respondsToSelector:@selector(originatedFromHID)] && [command originatedFromHID];
        if (!avrcp && !accessory && !hid) return;
        static int token = -1;
        if (token == -1 && notify_register_check("com.goldenappleguy.mixer/headset", &token) != NOTIFY_STATUS_OK) { token = -1; return; }
        // state: command type, plus where it came from (for SpringBoard's log)
        uint64_t state = type | (avrcp ? 0x100 : 0) | (accessory ? 0x200 : 0) | (hid ? 0x400 : 0);
        notify_set_state(token, state);
        notify_post("com.goldenappleguy.mixer/headset");
    } @catch (NSException *e) {}
}

%hook MRDRemoteControlServer
- (void)_sendRemoteControlCommand:(id)command completion:(id)completion {
    mhNotify(command);
    %orig;
}
%end

%ctor {
    // Mixer's off switch: the same file the other parts check
    if (access("/var/mobile/Library/Caches/com.goldenappleguy.mixer/all.off", F_OK) == 0) return;
    // mediaremoted isn't in the shared cache: checked on the phone only (17.0); missing = no hook
    Class c = NSClassFromString(@"MRDRemoteControlServer");
    if (!c || ![c instancesRespondToSelector:@selector(_sendRemoteControlCommand:completion:)]) return;
    %init;
}

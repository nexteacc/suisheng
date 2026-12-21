#import "AudioTap.h"

NSString *SuiShengInstallInputTap(AVAudioInputNode *node, AVAudioNodeTapBlock block) {
    @try {
        [node installTapOnBus:0 bufferSize:1024 format:nil block:block];
        return nil;
    } @catch (NSException *exception) {
        return exception.reason ?: exception.name;
    }
}

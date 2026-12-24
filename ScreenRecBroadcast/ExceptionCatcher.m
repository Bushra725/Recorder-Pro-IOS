#import "ExceptionCatcher.h"

NSException * _Nullable ScreenRecCatchException(void (^block)(void)) {
    @try {
        if (block) {
            block();
        }
    } @catch (NSException *exception) {
        return exception;
    }
    return nil;
}

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// AVAssetWriter raises NSExceptions that Swift cannot catch. A broadcast
/// extension that lets one through is killed, and ReplayKit then reports
/// "Attempted to start an invalid broadcast session".
FOUNDATION_EXPORT NSException * _Nullable ScreenRecCatchException(void (^block)(void));

NS_ASSUME_NONNULL_END

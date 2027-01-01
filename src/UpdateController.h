#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, OTAUpdateState) {
    OTAUpdateStateUnknown = 0,
    OTAUpdateStateEnabled = 1,
    OTAUpdateStateDisabled = 2,
};

@interface UpdateController : NSObject

+ (OTAUpdateState)currentUpdateState:(NSString * _Nullable * _Nullable)detailOut;
+ (int)executeDisableUpdates:(NSMutableString *)logOut;
+ (int)executeRestoreUpdates:(NSMutableString *)logOut;
+ (int)executeClearUpdateInfo:(NSMutableString *)logOut;
+ (void)checkUpdateServersWithCompletion:(void (^)(NSString *mesuStatus, BOOL mesuBlocked, NSString *gdmfStatus, BOOL gdmfBlocked))completion;

@end

NS_ASSUME_NONNULL_END

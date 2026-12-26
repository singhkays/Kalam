#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

BOOL KalamTryCatchObjCException(void (NS_NOESCAPE ^block)(void),
                                NSString * _Nullable * _Nullable outExceptionName);

#ifdef DEBUG
void KalamThrowTestObjCException(NSString *name);
#endif

NS_ASSUME_NONNULL_END

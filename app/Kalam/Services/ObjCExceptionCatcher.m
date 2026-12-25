#import "ObjCExceptionCatcher.h"

BOOL KalamTryCatchObjCException(void (NS_NOESCAPE ^block)(void),
                                NSString * _Nullable * _Nullable outExceptionName) {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (outExceptionName != NULL) {
            *outExceptionName = exception.name ?: @"UnknownNSException";
        }
        return NO;
    }
}

#ifdef DEBUG
void KalamThrowTestObjCException(NSString *name) {
    @throw [NSException exceptionWithName:name reason:@"synthetic test exception" userInfo:nil];
}
#endif

#import <Cocoa/Cocoa.h>
#import <InputMethodKit/InputMethodKit.h>

typedef NS_ENUM(NSInteger, YapDelivery) {
    YapDeliveryUnavailable, YapDeliverySent, YapDeliveryUncertain, YapDeliveryBlocked,
    YapDeliveryNoCaret, YapDeliveryComposing, YapDeliveryConnecting
};

IMKServer * _Nullable YapStartServer(void);
YapDelivery YapInsert(id _Nullable client, NSString * _Nonnull target, NSString * _Nonnull text, BOOL (NS_NOESCAPE ^ _Nonnull mayCommit)(void));
BOOL YapCanReceiveReturn(id _Nullable client, NSString * _Nonnull target);
YapDelivery YapInsertForReturn(id _Nullable client, NSString * _Nonnull target, NSString * _Nonnull text, BOOL (NS_NOESCAPE ^ _Nonnull mayCommit)(void));
void YapCheck(void (^ _Nonnull block)(void));
id _Nonnull YapTestClient(id _Nonnull view);

BOOL YapHasComposition(NSRange marked);
BOOL YapIsSafari(NSString * _Nonnull bundleIdentifier);

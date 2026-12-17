#import "InputBridge.h"

// IMK clients can be remote Objective-C proxies. A disconnected client can
// raise an exception, including after accepting the insert. Never retry it.
IMKServer *YapStartServer(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    @try {
        NSString *name = [bundle objectForInfoDictionaryKey:@"InputMethodConnectionName"];
        if (!name || !bundle.bundleIdentifier) return nil;
        return [[IMKServer alloc] initWithName:name bundleIdentifier:bundle.bundleIdentifier];
    } @catch (NSException *exception) { return nil; }
}

BOOL YapHasComposition(NSRange marked) {
    // Remote AppKit clients may return {NSNotFound, NSNotFound}.
    return marked.location != NSNotFound && marked.length > 0;
}

// An editor can decline a range, including just past the end of its text.
// Keep each lookup independent so the other edge can still be used safely.
static unichar YapNeighbor(id<IMKTextInput> client, NSUInteger index, BOOL before) {
    @try {
        NSString *unit = [client attributedSubstringFromRange:NSMakeRange(index, 1)].string;
        // Safari can expand a one-unit request to a whole grapheme (such as
        // a flag). Inspect the edge nearest the caret, without splitting text.
        if (!before && !unit.length) {
            // A request ending halfway through a surrogate pair can be
            // empty. Retry just that pair, never the surrounding sentence.
            unit = [client attributedSubstringFromRange:NSMakeRange(index, 2)].string;
        }
        if (!unit.length) return 0;
        return [unit characterAtIndex:before ? unit.length - 1 : 0];
    } @catch (NSException *exception) {
        return 0;
    }
}

static BOOL YapNeedsSeparator(unichar left, unichar right) {
    if (!left || !right) return NO;
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    if ([space characterIsMember:left] || [space characterIsMember:right]) return NO;
    static NSCharacterSet *open, *close;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        open = [NSCharacterSet characterSetWithCharactersInString:@"([{‘“'/-@#$"];
        close = [NSCharacterSet characterSetWithCharactersInString:@".,!?;:%…)]}’”'/-"];
    });
    return ![open characterIsMember:left] && ![close characterIsMember:right];
}

// Insert a replacement literally. At a word boundary, place the separator
// on the side that needs it. Don't probe beyond an ordinary end-of-word
// caret or guess what's on the other side of an unavailable range.
static NSString *YapSpacedText(id<IMKTextInput> client, NSString *text, NSRange caret) {
    if (caret.length || caret.location >= NSNotFound) return text;
    unichar left = caret.location ? YapNeighbor(client, caret.location - 1, YES) : 0;
    if (caret.location && !left) return text;
    if (!caret.location || [NSCharacterSet.whitespaceAndNewlineCharacterSet characterIsMember:left]) {
        unichar last = [text characterAtIndex:text.length - 1];
        if ([NSCharacterSet.whitespaceAndNewlineCharacterSet characterIsMember:last]) return text;
        unichar right = YapNeighbor(client, caret.location, NO);
        return YapNeedsSeparator(last, right) ? [text stringByAppendingString:@" "] : text;
    }
    if (left == 0x2019) {
        // A curly apostrophe can be either a contraction or a closing quote.
        static NSSet<NSString *> *endings;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            endings = [NSSet setWithArray:@[@"s", @"t", @"d", @"ll", @"ve", @"m", @"re"]];
        });
        if (text.length <= 2 && [endings containsObject:text.lowercaseString]) return text;
    }
    return YapNeedsSeparator(left, [text characterAtIndex:0])
        ? [@" " stringByAppendingString:text] : text;
}

BOOL YapIsSafari(NSString *bundleIdentifier) {
    return [bundleIdentifier isEqualToString:@"com.apple.Safari"] ||
           [bundleIdentifier isEqualToString:@"com.apple.SafariTechnologyPreview"];
}

BOOL YapCanReceiveReturn(id obj, NSString *target) {
    id<IMKTextInput> client = obj;
    @try {
        if (!client || !target.length || ![[client bundleIdentifier] isEqualToString:target]) return NO;
        NSRange caret = [client selectedRange];
        return caret.location < NSNotFound && caret.length < NSNotFound &&
               !YapHasComposition([client markedRange]);
    } @catch (NSException *exception) { return NO; }
}

static YapDelivery YapCommit(id obj, NSString *target, NSString *text, BOOL forReturn,
                             BOOL (NS_NOESCAPE ^mayCommit)(void)) {
    id<IMKTextInput> client = obj;
    BOOL sent = NO;
    @try {
        if (!client || !text.length || !target.length ||
            ![[client bundleIdentifier] isEqualToString:target]) return YapDeliveryUnavailable;
        NSRange caret = [client selectedRange];
        if (caret.location >= NSNotFound || caret.length >= NSNotFound) return YapDeliveryNoCaret;
        if (YapHasComposition([client markedRange])) return YapDeliveryComposing;
        text = YapSpacedText(client, text, caret);
        // Calls to the remote text client can pump the run loop. Revalidate
        // after probing spacing, at the last point before the one-way insert.
        if (!NSEqualRanges(caret, [client selectedRange])) return YapDeliveryBlocked;
        if (YapHasComposition([client markedRange])) return YapDeliveryComposing;
        if (!mayCommit()) return YapDeliveryBlocked;
        sent = YES;
        [client insertText:text replacementRange:NSMakeRange(NSNotFound, 0)];
        // Safari can send an insert event even when maxlength clips all
        // or part of the text. A page may also cancel beforeinput. Check
        // only the resulting selection, never the contents of the field.
        // A canceled edit may move the caret to the end, too. Any unexpected
        // position is ambiguous, so keep the transcript without resending.
        if (forReturn || YapIsSafari(target)) {
            if (!mayCommit()) return YapDeliveryUncertain;
            NSRange after = [client selectedRange];
            if (after.location >= NSNotFound || after.length ||
                after.location < caret.location || after.location - caret.location != text.length)
                return YapDeliveryUncertain;
            if (forReturn) {
                // Only authorize the actual Return after the editor reports
                // precisely the new text. Never fetch the rest of the draft.
                if (![[client bundleIdentifier] isEqualToString:target] || !mayCommit())
                    return YapDeliveryUncertain;
                NSRange inserted = NSMakeRange(caret.location, text.length);
                NSString *echo = [client attributedSubstringFromRange:inserted].string;
                if (![echo isEqualToString:text] || YapHasComposition([client markedRange]) ||
                    !NSEqualRanges([client selectedRange], after) || !mayCommit())
                    return YapDeliveryUncertain;
            }
        }
        return YapDeliverySent;
    } @catch (NSException *exception) {
        return sent ? YapDeliveryUncertain : YapDeliveryUnavailable;
    }
}

YapDelivery YapInsert(id obj, NSString *target, NSString *text, BOOL (NS_NOESCAPE ^mayCommit)(void)) {
    return YapCommit(obj, target, text, NO, mayCommit);
}

YapDelivery YapInsertForReturn(id obj, NSString *target, NSString *text, BOOL (NS_NOESCAPE ^mayCommit)(void)) {
    return YapCommit(obj, target, text, YES, mayCommit);
}

void YapCheck(void (^block)(void)) {
    @try { block(); }
    @catch (NSException *exception) {
        NSLog(@"Input check failed: %@",exception);
        exit(3);
    }
}

// Test only. Mirror an IMK client's plain-string response instead of
// attempting to serialize NSTextView's private font/layout attributes.
@interface YapTestEditor : NSObject
@property(nonatomic, strong) NSTextView *view;
@end

@implementation YapTestEditor
- (NSString *)bundleIdentifier { return @"test.editor"; }
- (NSRange)selectedRange { return self.view.selectedRange; }
- (NSRange)markedRange { return self.view.markedRange; }
- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range {
    if (NSMaxRange(range) > self.view.string.length) return nil;
    NSString *text = [self.view.string substringWithRange:range];
    return [[NSAttributedString alloc] initWithString:text];
}
- (void)insertText:(id)text replacementRange:(NSRange)range {
    [self.view insertText:text replacementRange:range];
}
@end

// Use anonymous in-process ports, never a registered service.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
id YapTestClient(id view) {
    NSConnection *service = [[NSConnection alloc] initWithReceivePort:[NSMachPort port] sendPort:nil];
    YapTestEditor *client = [YapTestEditor new];
    client.view = view;
    service.rootObject = client;
    NSConnection *peer = [[NSConnection alloc] initWithReceivePort:[NSMachPort port] sendPort:service.receivePort];
    peer.replyTimeout = 2;
    peer.requestTimeout = 2;
    return peer.rootProxy;
}
#pragma clang diagnostic pop

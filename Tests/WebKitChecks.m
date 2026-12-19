// Use a private, offscreen WebKit view. Only the synthetic document is
// accessible to this adapter. No global shortcuts or input sources are used.
#import "InputBridge.h"
#import <WebKit/WebKit.h>

static void runLoop(void) {
    [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                           beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.004]];
}

// An offscreen view has no system IMK connection. For this integration test
// the page supplies its selection and adjacent characters. Native insertion
// itself goes through the WebKit first responder and the real input bridge.
@interface BrowserClient : NSObject
@property(nonatomic, strong) WKWebView *webView;
@property(nonatomic, strong) id<NSObject, NSTextInputClient> editor;
@property(nonatomic) NSUInteger commits;
@end

@implementation BrowserClient
- (id)read:(NSString *)expression {
    __block id value;
    __block BOOL finished = NO;
    [self.webView evaluateJavaScript:expression
                   completionHandler:^(id result, NSError *error) {
                       if (error) {
                           NSLog(@"Fixture failed: %@", error.localizedDescription);
                           exit(2);
                       }
                       value = result;
                       finished = YES;
                   }];
    NSTimeInterval limit = NSProcessInfo.processInfo.systemUptime + 5;
    while (!finished && NSProcessInfo.processInfo.systemUptime < limit)
        runLoop();
    if (!finished) {
        NSLog(@"Timed out waiting for browser test");
        exit(3);
    }
    return value;
}
- (NSString *)bundleIdentifier {
    return @"com.apple.Safari";
}
- (NSRange)selectedRange {
    NSArray *offsets = [self read:@"readCaret()"];
    NSUInteger start = [offsets[0] unsignedIntegerValue];
    return NSMakeRange(start, [offsets[1] unsignedIntegerValue] - start);
}
- (NSRange)markedRange {
    return NSMakeRange(NSNotFound, 0);
}
- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range {
    NSString *script =
        [NSString stringWithFormat:@"value().slice(%lu,%lu)", (unsigned long)range.location,
                                   (unsigned long)NSMaxRange(range)];
    NSString *text = [self read:script];
    return [text isKindOfClass:NSString.class] ? [[NSAttributedString alloc] initWithString:text]
                                               : nil;
}
- (void)insertText:(id)text replacementRange:(NSRange)range {
    self.commits++;
    [self.editor insertText:text replacementRange:range];
}
@end

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
        configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
        NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 720, 640)
                                                       styleMask:NSWindowStyleMaskTitled
                                                         backing:NSBackingStoreBuffered
                                                           defer:NO];
        BrowserClient *client = [BrowserClient new];
        client.webView = [[WKWebView alloc] initWithFrame:window.contentView.bounds
                                            configuration:configuration];
        [window.contentView addSubview:client.webView];
        NSString *html = [NSString stringWithContentsOfFile:@"Tests/Browser.html"
                                                   encoding:NSUTF8StringEncoding
                                                      error:nil];
        if (!html.length)
            return 2;
        [client.webView loadHTMLString:html baseURL:nil];
        NSTimeInterval limit = NSProcessInfo.processInfo.systemUptime + 10;
        while (client.webView.loading || client.webView.estimatedProgress < 1) {
            if (NSProcessInfo.processInfo.systemUptime >= limit)
                return 3;
            runLoop();
        }
        [window makeFirstResponder:client.webView];
        client.editor = (id)window.firstResponder;
        if (![client.editor respondsToSelector:@selector(insertText:replacementRange:)])
            return 4;
        int count = [[client read:@"cases.length"] intValue];
        if (count < 1)
            return 5;
        for (int i = 0; i < count; i++) {
            NSDictionary *test = [client read:[NSString stringWithFormat:@"show(%d)", i]];
            YapDelivery expected =
                [test[@"uncertain"] boolValue] ? YapDeliveryUncertain : YapDeliverySent;
            NSUInteger repeats = [test[@"repeat"] unsignedIntegerValue];
            client.commits = 0;
            for (NSUInteger j = 0; j < repeats; j++) {
                YapDelivery status =
                    YapInsert(client, client.bundleIdentifier, test[@"sample"], ^BOOL {
                        return YES;
                    });
                if (status != expected) {
                    NSLog(@"Unexpected delivery %ld for %@", (long)status, test[@"name"]);
                    return 1;
                }
            }
            if (client.commits != repeats || ![[client read:@"readResult().ok"] boolValue]) {
                NSLog(@"Unexpected text or event count for %@", test[@"name"]);
                return 1;
            }
        }
        printf("%d offline WebKit controls passed, including cancellations and length limits\n",
               count);
        return 0;
    }
}

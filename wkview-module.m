// Native macOS WKWebView dynamic module for Emacs NS.
// One WKWebView per Emacs buffer, positioned via Emacs window pixel edges.

#import <Cocoa/Cocoa.h>
#import <CommonCrypto/CommonDigest.h>
#import <WebKit/WebKit.h>
#import <emacs-module.h>
#import <fcntl.h>
#import <math.h>
#import <string.h>
#include <sys/stat.h>
#import <unistd.h>

int plugin_is_GPL_compatible;

// Container view absorbs any key events that bubble up out of WKWebView so
// unhandled browser keys never leak into EmacsView.
@interface WKViewContainerView : NSView
@end

@implementation WKViewContainerView
- (void)keyDown:(NSEvent *)event { (void)event; }
- (void)keyUp:(NSEvent *)event { (void)event; }
- (void)noResponderFor:(SEL)eventSelector { (void)eventSelector; }
@end

@interface WKViewSession : NSObject <WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate>
@property (nonatomic, assign) int64_t sessionId;
@property (nonatomic, strong) WKViewContainerView *container;
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, weak) NSWindow *hostWindow;
@property (nonatomic, assign) BOOL observing;
@property (nonatomic, assign) BOOL destroyed;
@property (nonatomic, assign) NSTimeInterval lastCrashReload;
@property (nonatomic, strong) NSMutableSet *activeDownloads;
@property (nonatomic, strong) NSMapTable *downloadPaths;
@property (nonatomic, copy) NSString *pendingURL;
- (void)cancelActiveDownloads;
@end

static NSMutableDictionary<NSNumber *, WKViewSession *> *g_sessions = nil;
static NSMapTable<NSWindow *, NSResponder *> *g_emacsResponders = nil;
static NSHashTable<NSEvent *> *g_deliveredKeys = nil;
static NSMutableArray<NSDictionary *> *g_pendingEvents = nil;
static NSMutableSet<NSString *> *g_reservedDownloadPaths = nil;
static NSMutableArray<WKUserScript *> *g_userScripts = nil;
static NSMutableArray<WKUserScript *> *g_userStyleScripts = nil;
static WKContentRuleList *g_contentRuleList = nil;
static uint64_t g_contentRulesGeneration = 0;
static BOOL g_compilingContentRules = NO;
static NSString *g_downloadDir = nil;
static id g_eventMonitor = nil;
static int64_t g_nextSessionId = 1;
static int g_notifyFd = -1;

static void notify_emacs(const char *kind, int64_t sessionId) {
    if (g_notifyFd < 0) return;
    char buf[64];
    int len = snprintf(buf, sizeof(buf), "%s %lld\n", kind, (long long)sessionId);
    if (len > 0 && len < (int)sizeof(buf)) {
        ssize_t ignored = write(g_notifyFd, buf, (size_t)len);
        (void)ignored;
    }
}

static void ensure_globals(void) {
    if (!g_sessions) {
        g_sessions = [NSMutableDictionary dictionary];
    }
    if (!g_emacsResponders) {
        g_emacsResponders = [NSMapTable weakToWeakObjectsMapTable];
    }
    if (!g_deliveredKeys) {
        g_deliveredKeys = [NSHashTable hashTableWithOptions:
                           NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality];
    }
    if (!g_pendingEvents) {
        g_pendingEvents = [NSMutableArray array];
    }
    if (!g_reservedDownloadPaths) {
        g_reservedDownloadPaths = [NSMutableSet set];
    }
    if (!g_userScripts) {
        g_userScripts = [NSMutableArray array];
    }
    if (!g_userStyleScripts) {
        g_userStyleScripts = [NSMutableArray array];
    }
}

static void apply_content_config_to_controller(WKUserContentController *ucc) {
    if (!ucc) return;
    [ucc removeAllUserScripts];
    for (WKUserScript *s in g_userStyleScripts) {
        [ucc addUserScript:s];
    }
    for (WKUserScript *s in g_userScripts) {
        [ucc addUserScript:s];
    }
    [ucc removeAllContentRuleLists];
    if (g_contentRuleList) {
        [ucc addContentRuleList:g_contentRuleList];
    }
}

static void apply_content_config_to_all_sessions(void) {
    for (WKViewSession *s in [g_sessions allValues]) {
        if (!s.destroyed && s.webView) {
            apply_content_config_to_controller(s.webView.configuration.userContentController);
        }
    }
}

static BOOL load_url_into_session(WKViewSession *session, NSString *urlStr) {
    if (!session || session.destroyed || !urlStr) return NO;
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return NO;
    if (url.isFileURL) {
        [session.webView loadFileURL:url allowingReadAccessToURL:[url URLByDeletingLastPathComponent]];
    } else {
        [session.webView loadRequest:[NSURLRequest requestWithURL:url]];
    }
    return YES;
}

static void flush_pending_urls(void) {
    for (WKViewSession *s in [g_sessions allValues]) {
        if (!s.destroyed && s.pendingURL) {
            NSString *urlStr = s.pendingURL;
            s.pendingURL = nil;
            load_url_into_session(s, urlStr);
        }
    }
}

static void enqueue_event(NSDictionary *event) {
    ensure_globals();
    @synchronized(g_pendingEvents) {
        [g_pendingEvents addObject:event];
    }
}

static NSString *resolve_download_dir(void) {
    if (g_downloadDir.length > 0) {
        return g_downloadDir;
    }
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"];
}

static NSString *sanitize_download_filename(NSString *suggested) {
    if (!suggested || suggested.length == 0) {
        return @"download";
    }
    NSCharacterSet *ctrl = [NSCharacterSet controlCharacterSet];
    NSString *clean = [[suggested componentsSeparatedByCharactersInSet:ctrl] componentsJoinedByString:@""];
    NSCharacterSet *seps = [NSCharacterSet characterSetWithCharactersInString:@"/\\"];
    NSArray<NSString *> *parts = [clean componentsSeparatedByCharactersInSet:seps];
    NSString *name = @"";
    for (NSInteger i = (NSInteger)parts.count - 1; i >= 0; i--) {
        NSString *part = parts[(NSUInteger)i];
        if (part.length > 0) {
            name = part;
            break;
        }
    }
    name = [name stringByReplacingOccurrencesOfString:@":" withString:@"_"];
    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    name = [name stringByTrimmingCharactersInSet:ws];
    while (name.length > 0) {
        unichar c = [name characterAtIndex:0];
        if (c == '.' || [ws characterIsMember:c]) {
            name = [name substringFromIndex:1];
        } else {
            break;
        }
    }
    name = [name stringByTrimmingCharactersInSet:ws];
    if (name.length == 0 || [name isEqualToString:@"."] || [name isEqualToString:@".."]) {
        return @"download";
    }
    return name;
}

static NSString *reserve_unique_download_path(NSString *dir, NSString *suggested, NSError **outError) {
    ensure_globals();
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *expandedDir = [dir stringByExpandingTildeInPath];
    if (![fm createDirectoryAtPath:expandedDir withIntermediateDirectories:YES attributes:nil error:outError]) {
        return nil;
    }
    NSString *stdDir = [expandedDir stringByResolvingSymlinksInPath];
    NSString *base = sanitize_download_filename(suggested);
    NSString *ext = [base pathExtension];
    NSString *stem = [base stringByDeletingPathExtension];
    if (stem.length == 0) {
        stem = @"download";
    }
    @synchronized(g_reservedDownloadPaths) {
        for (int i = 0; i < 10000; i++) {
            NSString *candidate;
            if (i == 0) {
                candidate = base;
            } else if (ext.length > 0) {
                candidate = [NSString stringWithFormat:@"%@ (%d).%@", stem, i, ext];
            } else {
                candidate = [NSString stringWithFormat:@"%@ (%d)", stem, i];
            }
            NSString *path = [stdDir stringByAppendingPathComponent:candidate];
            NSString *parent = [[path stringByDeletingLastPathComponent] stringByResolvingSymlinksInPath];
            if (![parent isEqualToString:stdDir]) {
                continue;
            }
            NSString *key = [path lowercaseString];
            struct stat st;
            if (lstat(path.fileSystemRepresentation, &st) != 0 &&
                ![g_reservedDownloadPaths containsObject:key]) {
                [g_reservedDownloadPaths addObject:key];
                return path;
            }
        }
        NSString *uid = [[NSUUID UUID] UUIDString];
        NSString *fallback = ext.length > 0
            ? [NSString stringWithFormat:@"%@-%@.%@", stem, uid, ext]
            : [NSString stringWithFormat:@"%@-%@", stem, uid];
        NSString *path = [stdDir stringByAppendingPathComponent:fallback];
        [g_reservedDownloadPaths addObject:[path lowercaseString]];
        return path;
    }
}

static void release_reserved_download_path(NSString *path) {
    if (!path || !g_reservedDownloadPaths) return;
    @synchronized(g_reservedDownloadPaths) {
        [g_reservedDownloadPaths removeObject:[path lowercaseString]];
    }
}

static BOOL response_has_attachment_disposition(NSURLResponse *response) {
    if (![response isKindOfClass:[NSHTTPURLResponse class]]) {
        return NO;
    }
    NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
    NSString *header = [http valueForHTTPHeaderField:@"Content-Disposition"];
    if (!header) return NO;
    NSString *trimmed = [header stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    static NSString *const kPrefix = @"attachment";
    if (trimmed.length < kPrefix.length) return NO;
    NSRange prefixRange = NSMakeRange(0, kPrefix.length);
    if ([trimmed compare:kPrefix options:NSCaseInsensitiveSearch range:prefixRange] != NSOrderedSame) {
        return NO;
    }
    if (trimmed.length == kPrefix.length) return YES;
    unichar next = [trimmed characterAtIndex:kPrefix.length];
    return (next == ';' ||
            [[NSCharacterSet whitespaceAndNewlineCharacterSet] characterIsMember:next]);
}

static BOOL view_is_in_session(NSResponder *responder, WKViewSession *session) {
    if (!session || session.destroyed || !session.container) return NO;
    if (![responder isKindOfClass:[NSView class]]) return NO;
    NSView *v = (NSView *)responder;
    return (v == session.container || [v isDescendantOf:session.container]);
}

static BOOL responder_is_any_wkview(NSResponder *responder) {
    for (WKViewSession *s in [g_sessions allValues]) {
        if (view_is_in_session(responder, s)) return YES;
    }
    return NO;
}

static NSResponder *find_emacs_responder(NSWindow *win) {
    if (!win) return nil;
    NSResponder *saved = [g_emacsResponders objectForKey:win];
    if (saved && !responder_is_any_wkview(saved)) {
        return saved;
    }
    if (win.firstResponder && !responder_is_any_wkview(win.firstResponder) &&
        [win.firstResponder isKindOfClass:[NSView class]] &&
        [[win.firstResponder className] containsString:@"Emacs"]) {
        [g_emacsResponders setObject:win.firstResponder forKey:win];
        return win.firstResponder;
    }
    NSView *content = win.contentView;
    if (content && [[content className] containsString:@"Emacs"]) {
        [g_emacsResponders setObject:content forKey:win];
        return content;
    }
    for (NSView *sub in content.subviews) {
        if ([[sub className] containsString:@"Emacs"]) {
            [g_emacsResponders setObject:sub forKey:win];
            return sub;
        }
    }
    if (content) {
        [g_emacsResponders setObject:content forKey:win];
    }
    return content;
}

static void blur_session(WKViewSession *session) {
    if (!session || !session.hostWindow) return;
    NSWindow *win = session.hostWindow;
    if (view_is_in_session(win.firstResponder, session)) {
        NSResponder *emacs = find_emacs_responder(win);
        if (emacs) {
            [win makeFirstResponder:emacs];
        }
    }
}

static WKViewSession *focused_session_in_window(NSWindow *win) {
    if (!win) return nil;
    NSResponder *fr = win.firstResponder;
    for (WKViewSession *s in [g_sessions allValues]) {
        if (s.hostWindow == win && view_is_in_session(fr, s)) {
            return s;
        }
    }
    return nil;
}

static BOOL handle_focused_key_event(WKViewSession *session, NSEvent *event) {
    NSEventModifierFlags mods = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    NSString *chars = event.charactersIgnoringModifiers ?: @"";

    // Plain ESC, Ctrl+`, or Ctrl+g returns keyboard focus to Emacs/Evil.
    BOOL plainEsc = (mods == 0 && event.keyCode == 53);
    BOOL ctrlOnly = (mods & NSEventModifierFlagControl) &&
                    !(mods & NSEventModifierFlagCommand) &&
                    !(mods & NSEventModifierFlagOption);
    BOOL ctrlBacktick = ctrlOnly && ([chars isEqualToString:@"`"] || [chars isEqualToString:@"~"] || event.keyCode == 50);
    BOOL ctrlG = ctrlOnly && [[chars lowercaseString] isEqualToString:@"g"];
    if (plainEsc || ctrlBacktick || ctrlG) {
        blur_session(session);
        notify_emacs("blur", session.sessionId);
        return YES;
    }

    // Standard macOS Cmd shortcuts (Emacs NS otherwise intercepts them).
    BOOL cmdOnly = (mods & NSEventModifierFlagCommand) &&
                   !(mods & NSEventModifierFlagControl) &&
                   !(mods & NSEventModifierFlagOption);
    if (cmdOnly) {
        NSString *lower = [chars lowercaseString];
        BOOL shift = (mods & NSEventModifierFlagShift) != 0;
        if ([lower isEqualToString:@"c"] && !shift) {
            [NSApp sendAction:@selector(copy:) to:nil from:nil];
            return YES;
        }
        if ([lower isEqualToString:@"v"] && !shift) {
            [NSApp sendAction:@selector(paste:) to:nil from:nil];
            return YES;
        }
        if ([lower isEqualToString:@"x"] && !shift) {
            [NSApp sendAction:@selector(cut:) to:nil from:nil];
            return YES;
        }
        if ([lower isEqualToString:@"a"] && !shift) {
            [NSApp sendAction:@selector(selectAll:) to:nil from:nil];
            return YES;
        }
        if ([lower isEqualToString:@"z"]) {
            [NSApp sendAction:(shift ? @selector(redo:) : @selector(undo:)) to:nil from:nil];
            return YES;
        }
        if ([lower isEqualToString:@"r"] && !shift) {
            [session.webView reload];
            return YES;
        }
        if ([chars isEqualToString:@"["] && !shift) {
            if (session.webView.canGoBack) [session.webView goBack];
            return YES;
        }
        if ([chars isEqualToString:@"]"] && !shift) {
            if (session.webView.canGoForward) [session.webView goForward];
            return YES;
        }
        if ([chars isEqualToString:@"="] || [chars isEqualToString:@"+"]) {
            session.webView.pageZoom = fmin(3.0, session.webView.pageZoom + 0.1);
            notify_emacs("update", session.sessionId);
            return YES;
        }
        if ([chars isEqualToString:@"-"]) {
            session.webView.pageZoom = fmax(0.3, session.webView.pageZoom - 0.1);
            notify_emacs("update", session.sessionId);
            return YES;
        }
        if ([chars isEqualToString:@"0"] && !shift) {
            session.webView.pageZoom = 1.0;
            notify_emacs("update", session.sessionId);
            return YES;
        }
    }

    return NO;
}

static void ensure_event_monitor(void) {
    if (g_eventMonitor) return;
    NSEventMask mask = NSEventMaskKeyDown | NSEventMaskLeftMouseDown;
    g_eventMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent *(NSEvent *event) {
        NSWindow *win = event.window ?: [NSApp keyWindow];
        if (!win) return event;

        if (event.type == NSEventTypeLeftMouseDown) {
            WKViewSession *hitSession = nil;
            for (WKViewSession *s in [g_sessions allValues]) {
                if (s.destroyed || s.hostWindow != win || s.container.isHiddenOrHasHiddenAncestor) {
                    continue;
                }
                NSPoint pt = [s.container convertPoint:event.locationInWindow fromView:nil];
                if (NSPointInRect(pt, s.container.bounds)) {
                    hitSession = s;
                    break;
                }
            }
            if (hitSession) {
                notify_emacs("select", hitSession.sessionId);
            } else {
                WKViewSession *focused = focused_session_in_window(win);
                if (focused) {
                    blur_session(focused);
                    notify_emacs("blur", focused.sessionId);
                }
            }
            return event;
        }

        if (event.type == NSEventTypeKeyDown) {
            // Drop unhandled key-downs asynchronously re-dispatched by WebKit.
            if ([g_deliveredKeys containsObject:event]) {
                return nil;
            }
            WKViewSession *focused = focused_session_in_window(win);
            if (!focused) {
                return event;
            }
            if (handle_focused_key_event(focused, event)) {
                return nil;
            }
            [g_deliveredKeys addObject:event];
            return event;
        }

        return event;
    }];
}

static void maybe_remove_event_monitor(void) {
    if (g_sessions.count == 0 && g_eventMonitor) {
        [NSEvent removeMonitor:g_eventMonitor];
        g_eventMonitor = nil;
    }
}

@implementation WKViewSession

- (instancetype)init {
    self = [super init];
    if (self) {
        _activeDownloads = [NSMutableSet set];
        _downloadPaths = [NSMapTable strongToStrongObjectsMapTable];
    }
    return self;
}

- (void)startObserving {
    if (self.observing || !self.webView) return;
    [self.webView addObserver:self forKeyPath:@"title" options:0 context:NULL];
    [self.webView addObserver:self forKeyPath:@"URL" options:0 context:NULL];
    [self.webView addObserver:self forKeyPath:@"loading" options:0 context:NULL];
    self.observing = YES;
}

- (void)stopObserving {
    if (!self.observing || !self.webView) return;
    [self.webView removeObserver:self forKeyPath:@"title"];
    [self.webView removeObserver:self forKeyPath:@"URL"];
    [self.webView removeObserver:self forKeyPath:@"loading"];
    self.observing = NO;
}

- (void)cancelActiveDownloads {
    if (@available(macOS 11.3, *)) {
        for (WKDownload *dl in [self.activeDownloads copy]) {
            dl.delegate = nil;
            [dl cancel:nil];
        }
    }
    for (NSString *path in [self.downloadPaths objectEnumerator]) {
        release_reserved_download_path(path);
    }
    [self.activeDownloads removeAllObjects];
    [self.downloadPaths removeAllObjects];
}

- (void)dealloc {
    [self cancelActiveDownloads];
    [self stopObserving];
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    (void)keyPath; (void)object; (void)change; (void)context;
    if (!self.destroyed) {
        notify_emacs("update", self.sessionId);
    }
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    (void)webView; (void)navigation;
    if (!self.destroyed) {
        notify_emacs("update", self.sessionId);
    }
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    if (self.destroyed) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastCrashReload > 2.0) {
        self.lastCrashReload = now;
        [webView reload];
    }
    notify_emacs("update", self.sessionId);
}

// Open target="_blank" links in the same WKWebView instead of dropping them.
- (WKWebView *)webView:(WKWebView *)webView
createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
           forNavigationAction:(WKNavigationAction *)navigationAction
                windowFeatures:(WKWindowFeatures *)windowFeatures {
    (void)configuration; (void)windowFeatures;
    if (!navigationAction.targetFrame && navigationAction.request.URL) {
        [webView loadRequest:navigationAction.request];
    }
    return nil;
}

- (void)webView:(WKWebView *)webView
decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    (void)webView;
    if (@available(macOS 11.3, *)) {
        if (navigationAction.shouldPerformDownload) {
            decisionHandler(WKNavigationActionPolicyDownload);
            return;
        }
    }
    decisionHandler(WKNavigationActionPolicyAllow);
}

- (void)webView:(WKWebView *)webView
decidePolicyForNavigationResponse:(WKNavigationResponse *)navigationResponse
decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler {
    (void)webView;
    if (!navigationResponse.canShowMIMEType ||
        response_has_attachment_disposition(navigationResponse.response)) {
        if (@available(macOS 11.3, *)) {
            decisionHandler(WKNavigationResponsePolicyDownload);
            return;
        }
    }
    decisionHandler(WKNavigationResponsePolicyAllow);
}

- (void)attachDownload:(WKDownload *)download API_AVAILABLE(macos(11.3)) {
    if (self.destroyed) {
        [download cancel:nil];
        return;
    }
    [self.activeDownloads addObject:download];
    download.delegate = self;
}

- (void)webView:(WKWebView *)webView
navigationAction:(WKNavigationAction *)navigationAction
didBecomeDownload:(WKDownload *)download API_AVAILABLE(macos(11.3)) {
    (void)webView; (void)navigationAction;
    [self attachDownload:download];
}

- (void)webView:(WKWebView *)webView
navigationResponse:(WKNavigationResponse *)navigationResponse
didBecomeDownload:(WKDownload *)download API_AVAILABLE(macos(11.3)) {
    (void)webView; (void)navigationResponse;
    [self attachDownload:download];
}

- (void)download:(WKDownload *)download
decideDestinationUsingResponse:(NSURLResponse *)response
suggestedFilename:(NSString *)suggestedFilename
completionHandler:(void (^)(NSURL * _Nullable destination))completionHandler API_AVAILABLE(macos(11.3)) {
    (void)response;
    if (self.destroyed) {
        completionHandler(nil);
        return;
    }
    NSError *err = nil;
    NSString *destPath = reserve_unique_download_path(resolve_download_dir(), suggestedFilename, &err);
    if (!destPath) {
        [self.activeDownloads removeObject:download];
        download.delegate = nil;
        enqueue_event(@{
            @"kind": @"download",
            @"sid": @(self.sessionId),
            @"state": @"failed",
            @"path": sanitize_download_filename(suggestedFilename),
            @"error": err.localizedDescription ?: @"Cannot create download directory",
        });
        notify_emacs("download", self.sessionId);
        completionHandler(nil);
        return;
    }
    [self.downloadPaths setObject:destPath forKey:download];
    enqueue_event(@{
        @"kind": @"download",
        @"sid": @(self.sessionId),
        @"state": @"started",
        @"path": destPath,
    });
    notify_emacs("download", self.sessionId);
    completionHandler([NSURL fileURLWithPath:destPath]);
}

- (void)downloadDidFinish:(WKDownload *)download API_AVAILABLE(macos(11.3)) {
    NSString *destPath = [self.downloadPaths objectForKey:download];
    [self.downloadPaths removeObjectForKey:download];
    [self.activeDownloads removeObject:download];
    download.delegate = nil;
    release_reserved_download_path(destPath);
    if (!self.destroyed) {
        enqueue_event(@{
            @"kind": @"download",
            @"sid": @(self.sessionId),
            @"state": @"finished",
            @"path": destPath ?: @"",
        });
        notify_emacs("download", self.sessionId);
    }
}

- (void)download:(WKDownload *)download
didFailWithError:(NSError *)error
      resumeData:(NSData *)resumeData API_AVAILABLE(macos(11.3)) {
    (void)resumeData;
    NSString *destPath = [self.downloadPaths objectForKey:download];
    [self.downloadPaths removeObjectForKey:download];
    [self.activeDownloads removeObject:download];
    download.delegate = nil;
    release_reserved_download_path(destPath);
    if (!self.destroyed) {
        enqueue_event(@{
            @"kind": @"download",
            @"sid": @(self.sessionId),
            @"state": @"failed",
            @"path": destPath ?: @"",
            @"error": error.localizedDescription ?: @"Download failed",
        });
        notify_emacs("download", self.sessionId);
    }
}

@end

// --- Emacs module helpers ---------------------------------------------------

static NSString *copy_emacs_string(emacs_env *env, emacs_value val) {
    ptrdiff_t size = 0;
    if (!env->copy_string_contents(env, val, NULL, &size)) {
        return nil;
    }
    if (size <= 1) return @"";
    char *buf = malloc((size_t)size);
    if (!buf) return nil;
    NSString *result = nil;
    if (env->copy_string_contents(env, val, buf, &size)) {
        result = [[NSString alloc] initWithBytes:buf
                                          length:(NSUInteger)(size - 1)
                                        encoding:NSUTF8StringEncoding];
    }
    free(buf);
    return result;
}

static emacs_value make_emacs_string(emacs_env *env, NSString *str) {
    if (!str) return env->intern(env, "nil");
    NSData *utf8 = [str dataUsingEncoding:NSUTF8StringEncoding];
    if (!utf8) return env->intern(env, "nil");
    if (utf8.length == 0) {
        return env->make_string(env, "", 0);
    }
    return env->make_string(env, (const char *)utf8.bytes, (ptrdiff_t)utf8.length);
}

static emacs_value signal_error(emacs_env *env, const char *msg) {
    emacs_value str = env->make_string(env, msg, (ptrdiff_t)strlen(msg));
    emacs_value data = env->funcall(env, env->intern(env, "list"), 1, &str);
    env->non_local_exit_signal(env, env->intern(env, "error"), data);
    return env->intern(env, "nil");
}

static NSUUID *uuid_for_profile_name(NSString *name) {
    NSString *prefixed = [@"wkview-profile:" stringByAppendingString:name];
    NSData *utf8 = [prefixed dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(utf8.bytes, (CC_LONG)utf8.length, digest);
    uuid_t bytes;
    memcpy(bytes, digest, sizeof(bytes));
    bytes[6] = (unsigned char)((bytes[6] & 0x0F) | 0x50); // deterministic UUID derived from SHA-256
    bytes[8] = (unsigned char)((bytes[8] & 0x3F) | 0x80); // RFC-4122 variant
    return [[NSUUID alloc] initWithUUIDBytes:bytes];
}

static WKViewSession *session_for_arg(emacs_env *env, emacs_value arg) {
    ensure_globals();
    int64_t sid = env->extract_integer(env, arg);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return) return nil;
    WKViewSession *s = g_sessions[@(sid)];
    return (s && !s.destroyed) ? s : nil;
}

// --- Exposed Elisp functions ------------------------------------------------

static emacs_value F_set_notify_process(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    if (g_notifyFd >= 0) {
        close(g_notifyFd);
        g_notifyFd = -1;
    }
    if (!env->is_not_nil(env, args[0])) {
        return env->intern(env, "nil");
    }
    int fd = env->open_channel(env, args[0]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return || fd < 0) {
        return env->intern(env, "nil");
    }
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }
    g_notifyFd = fd;
    return env->intern(env, "t");
}

static emacs_value F_bind_frame(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        ensure_globals();
        NSString *title = copy_emacs_string(env, args[0]);
        if (!title) return env->intern(env, "nil");
        for (NSWindow *win in [NSApp windows]) {
            if ([win.title isEqualToString:title]) {
                find_emacs_responder(win);
                return env->make_integer(env, (int64_t)win.windowNumber);
            }
        }
        return env->intern(env, "nil");
    }
}

static emacs_value F_create(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)data;
    @autoreleasepool {
        ensure_globals();
        WKWebsiteDataStore *store = nil;
        if (nargs == 0 || !env->is_not_nil(env, args[0])) {
            store = [WKWebsiteDataStore defaultDataStore];
        } else if (env->eq(env, args[0], env->intern(env, "ephemeral"))) {
            store = [WKWebsiteDataStore nonPersistentDataStore];
        } else if (env->eq(env, env->type_of(env, args[0]), env->intern(env, "string"))) {
            NSString *profile = copy_emacs_string(env, args[0]);
            if (env->non_local_exit_check(env) != emacs_funcall_exit_return || !profile) {
                return env->intern(env, "nil");
            }
            if (profile.length == 0) {
                return signal_error(env, "wkview: profile name must be non-empty");
            }
            if (@available(macOS 14.0, *)) {
                store = [WKWebsiteDataStore dataStoreForIdentifier:uuid_for_profile_name(profile)];
            } else {
                return signal_error(env, "wkview: named profiles require macOS 14.0 or later");
            }
        } else {
            return signal_error(env, "wkview: profile must be nil, 'ephemeral, or a non-empty string");
        }

        WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
        cfg.websiteDataStore = store;
        cfg.preferences.elementFullscreenEnabled = YES;
        apply_content_config_to_controller(cfg.userContentController);

        WKViewContainerView *container = [[WKViewContainerView alloc] initWithFrame:NSZeroRect];
        container.hidden = YES;

        WKWebView *webView = [[WKWebView alloc] initWithFrame:NSZeroRect configuration:cfg];
        webView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        webView.allowsBackForwardNavigationGestures = YES;
        [container addSubview:webView];

        WKViewSession *session = [[WKViewSession alloc] init];
        session.sessionId = g_nextSessionId++;
        session.container = container;
        session.webView = webView;
        webView.navigationDelegate = session;
        webView.UIDelegate = session;
        [session startObserving];

        g_sessions[@(session.sessionId)] = session;
        ensure_event_monitor();
        return env->make_integer(env, session.sessionId);
    }
}

static emacs_value F_destroy(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        if (!session) return env->intern(env, "nil");
        session.destroyed = YES;
        session.pendingURL = nil;
        blur_session(session);
        [session cancelActiveDownloads];
        [session stopObserving];
        session.webView.navigationDelegate = nil;
        session.webView.UIDelegate = nil;
        [session.webView stopLoading];
        [session.container removeFromSuperview];
        [g_sessions removeObjectForKey:@(session.sessionId)];
        maybe_remove_event_monitor();
        return env->intern(env, "t");
    }
}

static emacs_value F_load_url(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        NSString *urlStr = copy_emacs_string(env, args[1]);
        if (!session || !urlStr) return env->intern(env, "nil");
        if (![NSURL URLWithString:urlStr]) return env->intern(env, "nil");
        if (g_compilingContentRules) {
            session.pendingURL = urlStr;
            return env->intern(env, "t");
        }
        session.pendingURL = nil;
        return env->intern(env, load_url_into_session(session, urlStr) ? "t" : "nil");
    }
}

static emacs_value F_place(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        if (!session) return env->intern(env, "nil");

        int64_t winNum = env->extract_integer(env, args[1]);
        double x = (double)env->extract_integer(env, args[2]);
        double y = (double)env->extract_integer(env, args[3]);
        double w = (double)env->extract_integer(env, args[4]);
        double h = (double)env->extract_integer(env, args[5]);
        if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
            return env->intern(env, "nil");
        }

        NSWindow *win = [NSApp windowWithWindowNumber:(NSInteger)winNum];
        NSView *host = win.contentView;
        if (!win || !host || w <= 0.0 || h <= 0.0) {
            blur_session(session);
            session.container.hidden = YES;
            return env->intern(env, "nil");
        }

        find_emacs_responder(win);

        if (session.container.superview != host) {
            blur_session(session);
            [session.container removeFromSuperview];
            [host addSubview:session.container positioned:NSWindowAbove relativeTo:nil];
            session.hostWindow = win;
        }

        CGFloat ox = host.bounds.origin.x + x;
        CGFloat oy = host.isFlipped
            ? (host.bounds.origin.y + y)
            : (NSMaxY(host.bounds) - (y + h));
        NSRect rect = NSMakeRect(ox, oy, w, h);

        if (!NSEqualRects(session.container.frame, rect)) {
            session.container.frame = rect;
            session.webView.frame = session.container.bounds;
            [session.container setNeedsLayout:YES];
            [session.container layoutSubtreeIfNeeded];
        }
        if (session.container.isHidden) {
            session.container.hidden = NO;
            [session.webView setNeedsDisplay:YES];
        }
        return env->intern(env, "t");
    }
}

static emacs_value F_hide(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        if (!session) return env->intern(env, "nil");
        blur_session(session);
        session.container.hidden = YES;
        return env->intern(env, "t");
    }
}

static emacs_value F_focus(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        if (!session || !session.hostWindow || session.container.isHidden) {
            return env->intern(env, "nil");
        }
        find_emacs_responder(session.hostWindow);
        [session.hostWindow makeFirstResponder:session.webView];
        return env->intern(env, "t");
    }
}

static emacs_value F_blur(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        if (!session) return env->intern(env, "nil");
        blur_session(session);
        return env->intern(env, "t");
    }
}

static emacs_value F_focused_p(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        if (!session || !session.hostWindow) return env->intern(env, "nil");
        BOOL focused = view_is_in_session(session.hostWindow.firstResponder, session);
        return env->intern(env, focused ? "t" : "nil");
    }
}

static emacs_value F_reload(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        if (!session) return env->intern(env, "nil");
        [session.webView reload];
        return env->intern(env, "t");
    }
}

static emacs_value F_back(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        if (!session || !session.webView.canGoBack) return env->intern(env, "nil");
        [session.webView goBack];
        return env->intern(env, "t");
    }
}

static emacs_value F_forward(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        if (!session || !session.webView.canGoForward) return env->intern(env, "nil");
        [session.webView goForward];
        return env->intern(env, "t");
    }
}

static emacs_value F_set_zoom(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        if (!session) return env->intern(env, "nil");
        double factor = env->extract_float(env, args[1]);
        if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
            return env->intern(env, "nil");
        }
        session.webView.pageZoom = fmax(0.3, fmin(3.0, factor));
        return env->make_float(env, session.webView.pageZoom);
    }
}

static emacs_value F_eval_js(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        NSString *script = copy_emacs_string(env, args[1]);
        if (!session || !script) return env->intern(env, "nil");
        [session.webView evaluateJavaScript:script completionHandler:nil];
        return env->intern(env, "t");
    }
}

static emacs_value F_set_inspectable(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        if (!session) return env->intern(env, "nil");
        BOOL flag = env->is_not_nil(env, args[1]) ? YES : NO;
        if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
            return env->intern(env, "nil");
        }
        if (@available(macOS 13.3, *)) {
            session.webView.inspectable = flag;
            return env->intern(env, "t");
        }
        return env->intern(env, "nil");
    }
}

static void clear_find_selection(WKViewSession *session) {
    NSString *js = @"window.getSelection && window.getSelection().removeAllRanges();";
    if (@available(macOS 11.0, *)) {
        [session.webView evaluateJavaScript:js
                                    inFrame:nil
                             inContentWorld:[WKContentWorld defaultClientWorld]
                          completionHandler:nil];
    } else {
        [session.webView evaluateJavaScript:js completionHandler:nil];
    }
}

static emacs_value F_find(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        if (!session) return env->intern(env, "nil");
        NSString *query = copy_emacs_string(env, args[1]);
        if (env->non_local_exit_check(env) != emacs_funcall_exit_return || !query) {
            return env->intern(env, "nil");
        }
        BOOL backwards = (nargs >= 3 && env->is_not_nil(env, args[2])) ? YES : NO;
        BOOL caseSensitive = (nargs >= 4 && env->is_not_nil(env, args[3])) ? YES : NO;
        BOOL wraps = (nargs >= 5) ? (env->is_not_nil(env, args[4]) ? YES : NO) : YES;
        if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
            return env->intern(env, "nil");
        }

        if (query.length == 0) {
            clear_find_selection(session);
            return env->intern(env, "t");
        }

        if (@available(macOS 11.0, *)) {
            WKFindConfiguration *cfg = [[WKFindConfiguration alloc] init];
            cfg.backwards = backwards;
            cfg.caseSensitive = caseSensitive;
            cfg.wraps = wraps;
            int64_t sid = session.sessionId;
            __weak WKViewSession *weakSession = session;
            [session.webView findString:query
                      withConfiguration:cfg
                      completionHandler:^(WKFindResult *result) {
                WKViewSession *s = weakSession;
                if (!s || s.destroyed) return;
                enqueue_event(@{
                    @"kind": @"find",
                    @"sid": @(sid),
                    @"found": @(result.matchFound),
                    @"query": query,
                });
                notify_emacs("find", sid);
            }];
            return env->intern(env, "t");
        }
        return env->intern(env, "nil");
    }
}

static emacs_value F_find_clear(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        if (!session) return env->intern(env, "nil");
        clear_find_selection(session);
        return env->intern(env, "t");
    }
}

static emacs_value F_set_download_dir(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        ensure_globals();
        if (!env->is_not_nil(env, args[0])) {
            g_downloadDir = nil;
            return env->intern(env, "t");
        }
        NSString *dir = copy_emacs_string(env, args[0]);
        if (env->non_local_exit_check(env) != emacs_funcall_exit_return || !dir) {
            return env->intern(env, "nil");
        }
        g_downloadDir = [dir stringByExpandingTildeInPath];
        return env->intern(env, "t");
    }
}

static emacs_value F_set_user_scripts(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        ensure_globals();
        emacs_value Qconsp = env->intern(env, "consp");
        emacs_value Qcar = env->intern(env, "car");
        emacs_value Qcdr = env->intern(env, "cdr");
        emacs_value Qnth = env->intern(env, "nth");
        emacs_value Qstart = env->intern(env, "document-start");
        emacs_value Qend = env->intern(env, "document-end");

        NSMutableArray<WKUserScript *> *next = [NSMutableArray array];
        emacs_value cur = args[0];
        while (env->is_not_nil(env, cur)) {
            if (!env->is_not_nil(env, env->funcall(env, Qconsp, 1, &cur))) {
                return signal_error(env, "wkview: user scripts must be a list");
            }
            emacs_value item = env->funcall(env, Qcar, 1, &cur);
            if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
                return env->intern(env, "nil");
            }
            if (!env->is_not_nil(env, env->funcall(env, Qconsp, 1, &item))) {
                return signal_error(env, "wkview: each user script entry must be a list (source injection-time main-frame-only)");
            }
            emacs_value idx0[2] = { env->make_integer(env, 0), item };
            emacs_value idx1[2] = { env->make_integer(env, 1), item };
            emacs_value idx2[2] = { env->make_integer(env, 2), item };
            emacs_value vSource = env->funcall(env, Qnth, 2, idx0);
            emacs_value vAt = env->funcall(env, Qnth, 2, idx1);
            emacs_value vMain = env->funcall(env, Qnth, 2, idx2);
            if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
                return env->intern(env, "nil");
            }
            NSString *source = copy_emacs_string(env, vSource);
            if (env->non_local_exit_check(env) != emacs_funcall_exit_return || !source) {
                return env->intern(env, "nil");
            }
            WKUserScriptInjectionTime injTime;
            if (env->eq(env, vAt, Qstart)) {
                injTime = WKUserScriptInjectionTimeAtDocumentStart;
            } else if (env->eq(env, vAt, Qend) || !env->is_not_nil(env, vAt)) {
                injTime = WKUserScriptInjectionTimeAtDocumentEnd;
            } else {
                return signal_error(env, "wkview: injection-time must be 'document-start or 'document-end");
            }
            BOOL mainFrameOnly = env->is_not_nil(env, vMain) ? YES : NO;
            if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
                return env->intern(env, "nil");
            }
            WKUserScript *script = [[WKUserScript alloc] initWithSource:source
                                                          injectionTime:injTime
                                                       forMainFrameOnly:mainFrameOnly];
            [next addObject:script];
            cur = env->funcall(env, Qcdr, 1, &cur);
            if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
                return env->intern(env, "nil");
            }
        }
        g_userScripts = next;
        apply_content_config_to_all_sessions();
        return env->intern(env, "t");
    }
}

static emacs_value F_set_user_stylesheets(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        ensure_globals();
        emacs_value Qconsp = env->intern(env, "consp");
        emacs_value Qcar = env->intern(env, "car");
        emacs_value Qcdr = env->intern(env, "cdr");

        NSMutableArray<WKUserScript *> *next = [NSMutableArray array];
        emacs_value cur = args[0];
        while (env->is_not_nil(env, cur)) {
            if (!env->is_not_nil(env, env->funcall(env, Qconsp, 1, &cur))) {
                return signal_error(env, "wkview: user stylesheets must be a list of strings");
            }
            emacs_value item = env->funcall(env, Qcar, 1, &cur);
            if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
                return env->intern(env, "nil");
            }
            NSString *css = copy_emacs_string(env, item);
            if (env->non_local_exit_check(env) != emacs_funcall_exit_return || !css) {
                return env->intern(env, "nil");
            }
            NSError *err = nil;
            NSData *jsonData = [NSJSONSerialization dataWithJSONObject:@[css] options:0 error:&err];
            if (!jsonData) {
                return signal_error(env, "wkview: failed to JSON-encode stylesheet");
            }
            NSString *jsonArr = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
            jsonArr = [jsonArr stringByReplacingOccurrencesOfString:@"\u2028" withString:@"\\u2028"];
            jsonArr = [jsonArr stringByReplacingOccurrencesOfString:@"\u2029" withString:@"\\u2029"];
            NSString *js = [NSString stringWithFormat:
                @"(function(){var c=(%@)[0];function a(){var t=document.head||document.documentElement;if(!t)return false;var s=document.createElement('style');s.textContent=c;t.appendChild(s);return true;}if(!a())document.addEventListener('DOMContentLoaded',a,{once:true});})();",
                jsonArr];
            WKUserScript *script = [[WKUserScript alloc] initWithSource:js
                                                          injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                       forMainFrameOnly:NO];
            [next addObject:script];
            cur = env->funcall(env, Qcdr, 1, &cur);
            if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
                return env->intern(env, "nil");
            }
        }
        g_userStyleScripts = next;
        apply_content_config_to_all_sessions();
        return env->intern(env, "t");
    }
}

static emacs_value F_set_content_rules(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        ensure_globals();
        NSString *json = nil;
        if (env->is_not_nil(env, args[0])) {
            json = copy_emacs_string(env, args[0]);
            if (env->non_local_exit_check(env) != emacs_funcall_exit_return || !json) {
                return env->intern(env, "nil");
            }
        }
        uint64_t gen = ++g_contentRulesGeneration;
        if (!json || json.length == 0) {
            g_compilingContentRules = NO;
            g_contentRuleList = nil;
            apply_content_config_to_all_sessions();
            flush_pending_urls();
            [[WKContentRuleListStore defaultStore]
                removeContentRuleListForIdentifier:@"wkview-rules"
                                 completionHandler:^(NSError *error) { (void)error; }];
            return env->intern(env, "t");
        }
        g_compilingContentRules = YES;
        [[WKContentRuleListStore defaultStore]
            compileContentRuleListForIdentifier:@"wkview-rules"
                         encodedContentRuleList:json
                              completionHandler:^(WKContentRuleList *ruleList, NSError *error) {
            if (gen != g_contentRulesGeneration) return;
            g_compilingContentRules = NO;
            if (error || !ruleList) {
                NSString *msg = error.localizedDescription ?: @"Failed to compile content rules";
                flush_pending_urls();
                enqueue_event(@{
                    @"kind": @"rules",
                    @"gen": @(gen),
                    @"ok": @NO,
                    @"error": msg,
                });
                notify_emacs("rules", 0);
                return;
            }
            g_contentRuleList = ruleList;
            apply_content_config_to_all_sessions();
            flush_pending_urls();
            enqueue_event(@{
                @"kind": @"rules",
                @"gen": @(gen),
                @"ok": @YES,
            });
            notify_emacs("rules", 0);
        }];
        return env->intern(env, "t");
    }
}

static emacs_value F_drain_events(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)args; (void)data;
    @autoreleasepool {
        ensure_globals();
        NSArray<NSDictionary *> *batch = nil;
        @synchronized(g_pendingEvents) {
            if (g_pendingEvents.count == 0) {
                return env->intern(env, "nil");
            }
            batch = [g_pendingEvents copy];
            [g_pendingEvents removeAllObjects];
        }
        emacs_value Qlist = env->intern(env, "list");
        emacs_value Qcons = env->intern(env, "cons");
        emacs_value acc = env->intern(env, "nil");
        for (NSInteger i = (NSInteger)batch.count - 1; i >= 0; i--) {
            NSDictionary *ev = batch[(NSUInteger)i];
            NSString *kind = ev[@"kind"];
            emacs_value entry = env->intern(env, "nil");
            if ([kind isEqualToString:@"find"]) {
                int64_t sid = [ev[@"sid"] longLongValue];
                BOOL found = [ev[@"found"] boolValue];
                NSString *query = ev[@"query"] ?: @"";
                emacs_value items[4] = {
                    env->intern(env, "find"),
                    env->make_integer(env, sid),
                    env->intern(env, found ? "t" : "nil"),
                    make_emacs_string(env, query),
                };
                entry = env->funcall(env, Qlist, 4, items);
            } else if ([kind isEqualToString:@"download"]) {
                int64_t sid = [ev[@"sid"] longLongValue];
                NSString *state = ev[@"state"] ?: @"failed";
                NSString *path = ev[@"path"] ?: @"";
                NSString *err = ev[@"error"];
                emacs_value items[5] = {
                    env->intern(env, "download"),
                    env->make_integer(env, sid),
                    env->intern(env, [state UTF8String]),
                    make_emacs_string(env, path),
                    err ? make_emacs_string(env, err) : env->intern(env, "nil"),
                };
                entry = env->funcall(env, Qlist, 5, items);
            } else if ([kind isEqualToString:@"rules"]) {
                NSNumber *gen = ev[@"gen"];
                if (gen && [gen unsignedLongLongValue] != g_contentRulesGeneration) {
                    continue;
                }
                BOOL ok = [ev[@"ok"] boolValue];
                NSString *err = ev[@"error"];
                emacs_value items[3] = {
                    env->intern(env, "rules"),
                    env->intern(env, ok ? "t" : "nil"),
                    (!ok && err) ? make_emacs_string(env, err) : env->intern(env, "nil"),
                };
                entry = env->funcall(env, Qlist, 3, items);
            } else {
                continue;
            }
            emacs_value pair[2] = { entry, acc };
            acc = env->funcall(env, Qcons, 2, pair);
        }
        return acc;
    }
}

static emacs_value F_info(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs; (void)data;
    @autoreleasepool {
        WKViewSession *session = session_for_arg(env, args[0]);
        if (!session) return env->intern(env, "nil");
        emacs_value items[4] = {
            make_emacs_string(env, session.webView.URL.absoluteString ?: @""),
            make_emacs_string(env, session.webView.title ?: @""),
            env->intern(env, session.webView.isLoading ? "t" : "nil"),
            env->make_float(env, session.webView.pageZoom),
        };
        return env->funcall(env, env->intern(env, "list"), 4, items);
    }
}

static void defun(emacs_env *env, const char *name, ptrdiff_t min_arity, ptrdiff_t max_arity,
                  emacs_value (*fn)(emacs_env *, ptrdiff_t, emacs_value *, void *)) {
    emacs_value f = env->make_function(env, min_arity, max_arity, fn, NULL, NULL);
    emacs_value sym = env->intern(env, name);
    emacs_value args[2] = { sym, f };
    env->funcall(env, env->intern(env, "fset"), 2, args);
}

int emacs_module_init(struct emacs_runtime *runtime) {
    if ((size_t)runtime->size < sizeof(*runtime)) return 1;
    emacs_env *env = runtime->get_environment(runtime);
    if ((size_t)env->size < sizeof(struct emacs_env_28)) return 2;

    defun(env, "wkview--set-notify-process", 1, 1, F_set_notify_process);
    defun(env, "wkview--bind-frame", 1, 1, F_bind_frame);
    defun(env, "wkview--create", 0, 1, F_create);
    defun(env, "wkview--destroy", 1, 1, F_destroy);
    defun(env, "wkview--load-url", 2, 2, F_load_url);
    defun(env, "wkview--place", 6, 6, F_place);
    defun(env, "wkview--hide", 1, 1, F_hide);
    defun(env, "wkview--focus", 1, 1, F_focus);
    defun(env, "wkview--blur", 1, 1, F_blur);
    defun(env, "wkview--focused-p", 1, 1, F_focused_p);
    defun(env, "wkview--reload", 1, 1, F_reload);
    defun(env, "wkview--back", 1, 1, F_back);
    defun(env, "wkview--forward", 1, 1, F_forward);
    defun(env, "wkview--set-zoom", 2, 2, F_set_zoom);
    defun(env, "wkview--eval-js", 2, 2, F_eval_js);
    defun(env, "wkview--set-inspectable", 2, 2, F_set_inspectable);
    defun(env, "wkview--find", 2, 5, F_find);
    defun(env, "wkview--find-clear", 1, 1, F_find_clear);
    defun(env, "wkview--set-download-dir", 1, 1, F_set_download_dir);
    defun(env, "wkview--set-user-scripts", 1, 1, F_set_user_scripts);
    defun(env, "wkview--set-user-stylesheets", 1, 1, F_set_user_stylesheets);
    defun(env, "wkview--set-content-rules", 1, 1, F_set_content_rules);
    defun(env, "wkview--drain-events", 0, 0, F_drain_events);
    defun(env, "wkview--info", 1, 1, F_info);

    emacs_value feat = env->intern(env, "wkview-module");
    env->funcall(env, env->intern(env, "provide"), 1, &feat);
    return 0;
}

#import "IFarmStandaloneServer.h"
#import "../common/IFarmHidTouchCore.h"

#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <objc/message.h>

#include <arpa/inet.h>
#include <atomic>
#include <cstring>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <string>
#include <sys/socket.h>
#include <unistd.h>

typedef void *IOHIDEventRef;
typedef void *IOHIDEventSystemClientRef;

typedef IOHIDEventSystemClientRef (*CreateClientFn)(CFAllocatorRef);
typedef IOHIDEventRef (*CreateKeyboardFn)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, Boolean, uint32_t);
typedef void (*DispatchEventFn)(IOHIDEventSystemClientRef, IOHIDEventRef);

typedef void (*CARenderServerRenderDisplayFn)(kern_return_t, CFStringRef, IOSurfaceRef, int, int);
typedef IOSurfaceRef (*IOSurfCreateFn)(CFDictionaryRef);
typedef kern_return_t (*IOSurfLockFn)(IOSurfaceRef, uint32_t, uint32_t *);
typedef kern_return_t (*IOSurfUnlockFn)(IOSurfaceRef, uint32_t, uint32_t *);
typedef void *(*IOSurfBaseFn)(IOSurfaceRef);
typedef size_t (*IOSurfBprFn)(IOSurfaceRef);

namespace {

struct SurfApi {
    bool loaded = false;
    CARenderServerRenderDisplayFn renderDisplay = nullptr;
    IOSurfCreateFn create = nullptr;
    IOSurfLockFn lock = nullptr;
    IOSurfUnlockFn unlock = nullptr;
    IOSurfBaseFn baseAddr = nullptr;
    IOSurfBprFn bpr = nullptr;

    void ensureLoaded() {
        if (loaded) return;
        loaded = true;
        if (void *qc = dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_LAZY)) {
            renderDisplay = (CARenderServerRenderDisplayFn)dlsym(qc, "CARenderServerRenderDisplay");
        }
        if (void *io = dlopen("/System/Library/Frameworks/IOSurface.framework/IOSurface", RTLD_LAZY)) {
            create = (IOSurfCreateFn)dlsym(io, "IOSurfaceCreate");
            lock = (IOSurfLockFn)dlsym(io, "IOSurfaceLock");
            unlock = (IOSurfUnlockFn)dlsym(io, "IOSurfaceUnlock");
            baseAddr = (IOSurfBaseFn)dlsym(io, "IOSurfaceGetBaseAddress");
            bpr = (IOSurfBprFn)dlsym(io, "IOSurfaceGetBytesPerRow");
        }
    }
};

static SurfApi g_surfApi;

struct HidKeyApi {
    bool loaded = false;
    IOHIDEventSystemClientRef client = nullptr;
    CreateKeyboardFn createKeyboard = nullptr;
    DispatchEventFn dispatchEvent = nullptr;

    void ensureLoaded() {
        if (loaded) return;
        loaded = true;
        void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
        if (!h) return;
        auto createClient = (CreateClientFn)dlsym(h, "IOHIDEventSystemClientCreate");
        createKeyboard = (CreateKeyboardFn)dlsym(h, "IOHIDEventCreateKeyboardEvent");
        dispatchEvent = (DispatchEventFn)dlsym(h, "IOHIDEventSystemClientDispatchEvent");
        if (createClient) {
            client = createClient(kCFAllocatorDefault);
        }
    }

    void pressButton(uint32_t usagePage, uint32_t usage, int holdMs = 55) {
        ensureLoaded();
        if (!client || !createKeyboard || !dispatchEvent) return;
        uint64_t ts = mach_absolute_time();
        IOHIDEventRef down = createKeyboard(kCFAllocatorDefault, ts, usagePage, usage, true, 0);
        if (down) {
            dispatchEvent(client, down);
            CFRelease(down);
        }
        usleep((useconds_t)(holdMs * 1000));
        uint64_t ts2 = mach_absolute_time();
        IOHIDEventRef up = createKeyboard(kCFAllocatorDefault, ts2, usagePage, usage, false, 0);
        if (up) {
            dispatchEvent(client, up);
            CFRelease(up);
        }
    }
};

static HidKeyApi g_keyApi;

static IOSurfaceRef createCaptureSurface(int w, int h) {
    g_surfApi.ensureLoaded();
    if (!g_surfApi.create) return nullptr;
    int bpr = ((w * 4) + 63) & ~63;
    NSDictionary *props = @{
        @"IOSurfaceWidth": @(w),
        @"IOSurfaceHeight": @(h),
        @"IOSurfaceBytesPerElement": @(4),
        @"IOSurfaceBytesPerRow": @(bpr),
        @"IOSurfaceAllocSize": @(bpr * h),
        @"IOSurfacePixelFormat": @(0x42475241) // 'BGRA'
    };
    return g_surfApi.create((__bridge CFDictionaryRef)props);
}

static NSData *captureScreenJpegOrPng(BOOL asPng, CGFloat scalePct, CGFloat jpegQuality) {
    g_surfApi.ensureLoaded();
    if (!g_surfApi.renderDisplay || !g_surfApi.lock || !g_surfApi.unlock || !g_surfApi.baseAddr || !g_surfApi.bpr) {
        return nil;
    }
    CGSize native = [UIScreen mainScreen].nativeBounds.size;
    int w = MAX(120, (int)llround(native.width));
    int h = MAX(120, (int)llround(native.height));
    IOSurfaceRef surf = createCaptureSurface(w, h);
    if (!surf) return nil;

    g_surfApi.renderDisplay(0, CFSTR("LCD"), surf, 0, 0);
    g_surfApi.lock(surf, 1 /* kIOSurfaceLockReadOnly */, NULL);
    void *base = g_surfApi.baseAddr(surf);
    size_t bpr = g_surfApi.bpr(surf);

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        base, (size_t)w, (size_t)h, 8, bpr, cs,
        kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    CGImageRef cgImg = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
    if (ctx) CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    g_surfApi.unlock(surf, 1 /* kIOSurfaceLockReadOnly */, NULL);
    CFRelease(surf);

    if (!cgImg) return nil;

    UIImage *uiImg = [UIImage imageWithCGImage:cgImg];
    CGImageRelease(cgImg);

    if (!asPng && scalePct > 5.0 && scalePct < 99.0) {
        CGFloat factor = scalePct / 100.0;
        CGSize target = CGSizeMake(MAX(80.0, floor(w * factor)), MAX(80.0, floor(h * factor)));
        UIGraphicsBeginImageContextWithOptions(target, YES, 1.0);
        [uiImg drawInRect:CGRectMake(0, 0, target.width, target.height)];
        UIImage *scaled = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        if (scaled) uiImg = scaled;
    }

    return asPng ? UIImagePNGRepresentation(uiImg) : UIImageJPEGRepresentation(uiImg, jpegQuality);
}

static BOOL openAppByBundleId(NSString *bundleId) {
    if (bundleId.length == 0) return NO;
    @try {
        Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
        if (!wsCls) return NO;
        SEL selDef = NSSelectorFromString(@"defaultWorkspace");
        id ws = ((id (*)(id, SEL))objc_msgSend)((id)wsCls, selDef);
        SEL selOpen = NSSelectorFromString(@"openApplicationWithBundleID:");
        if (ws && [ws respondsToSelector:selOpen]) {
            return ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, selOpen, bundleId);
        }
    } @catch (NSException *ex) {
        (void)ex;
    }
    return NO;
}

static BOOL openUrlString(NSString *urlStr) {
    if (urlStr.length == 0) return NO;
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return NO;
    @try {
        Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
        if (wsCls) {
            SEL selDef = NSSelectorFromString(@"defaultWorkspace");
            id ws = ((id (*)(id, SEL))objc_msgSend)((id)wsCls, selDef);
            SEL selOpen = NSSelectorFromString(@"openSensitiveURL:withOptions:");
            if (ws && [ws respondsToSelector:selOpen]) {
                return ((BOOL (*)(id, SEL, id, id))objc_msgSend)(ws, selOpen, url, nil);
            }
        }
    } @catch (NSException *ex) {
        (void)ex;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
    });
    return YES;
}

static void sendAll(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, 0);
        if (n <= 0) break;
        sent += (size_t)n;
    }
}

static void sendHttpJson(int fd, int statusCode, NSDictionary *obj) {
    NSError *err = nil;
    NSData *body = [NSJSONSerialization dataWithJSONObject:(obj ?: @{}) options:0 error:&err];
    if (!body) body = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
    const char *reason = (statusCode == 200) ? "OK" : (statusCode == 404 ? "Not Found" : "Error");
    char hdr[256];
    int hlen = snprintf(hdr, sizeof(hdr),
                        "HTTP/1.1 %d %s\r\n"
                        "Content-Type: application/json; charset=utf-8\r\n"
                        "Content-Length: %lu\r\n"
                        "Connection: close\r\n\r\n",
                        statusCode, reason, (unsigned long)body.length);
    sendAll(fd, hdr, (size_t)hlen);
    sendAll(fd, body.bytes, body.length);
}

} // namespace

@interface IFarmStandaloneServer () {
    int _httpFd;
    int _mjpegFd;
    std::atomic<int> _mjpegFps;
    std::atomic<int> _mjpegScale;
    std::atomic<int> _mjpegQuality;
}
@property (nonatomic, readwrite) BOOL running;
@property (nonatomic, readwrite) uint16_t httpPort;
@property (nonatomic, readwrite) uint16_t mjpegPort;
@property (nonatomic, readwrite) uint64_t totalHttpRequests;
@end

@implementation IFarmStandaloneServer

+ (instancetype)sharedServer {
    static IFarmStandaloneServer *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[IFarmStandaloneServer alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _httpFd = -1;
        _mjpegFd = -1;
        _mjpegFps.store(10);
        _mjpegScale.store(35);
        _mjpegQuality.store(35);
    }
    return self;
}

- (int)bindTcpPort:(uint16_t)port {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int opt = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &opt, sizeof(opt));
#endif
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(port);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0 || listen(fd, 32) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

- (BOOL)startWithHttpPort:(uint16_t)httpPort mjpegPort:(uint16_t)mjpegPort {
    if (self.running) return YES;
    _httpFd = [self bindTcpPort:httpPort];
    if (_httpFd < 0) return NO;
    _mjpegFd = [self bindTcpPort:mjpegPort];

    self.httpPort = httpPort;
    self.mjpegPort = mjpegPort;
    self.running = YES;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self httpAcceptLoop];
    });
    if (_mjpegFd >= 0) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [self mjpegAcceptLoop];
        });
    }
    return YES;
}

- (void)stop {
    self.running = NO;
    if (_httpFd >= 0) { shutdown(_httpFd, SHUT_RDWR); close(_httpFd); _httpFd = -1; }
    if (_mjpegFd >= 0) { shutdown(_mjpegFd, SHUT_RDWR); close(_mjpegFd); _mjpegFd = -1; }
}

- (void)httpAcceptLoop {
    while (self.running && _httpFd >= 0) {
        struct sockaddr_in ca;
        socklen_t clen = sizeof(ca);
        int cfd = accept(_httpFd, (struct sockaddr *)&ca, &clen);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            break;
        }
        int one = 1;
        setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
        setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [self handleHttpClient:cfd];
        });
    }
}

- (void)handleHttpClient:(int)cfd {
    struct timeval tv{5, 0};
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    std::string raw;
    char buf[4096];
    size_t hdrEnd = std::string::npos;
    size_t contentLen = 0;

    while (raw.size() < 262144) {
        ssize_t n = recv(cfd, buf, sizeof(buf), 0);
        if (n <= 0) break;
        raw.append(buf, (size_t)n);
        if (hdrEnd == std::string::npos) {
            hdrEnd = raw.find("\r\n\r\n");
            if (hdrEnd != std::string::npos) {
                std::string hdrs = raw.substr(0, hdrEnd);
                size_t clPos = hdrs.find("Content-Length:");
                if (clPos == std::string::npos) clPos = hdrs.find("content-length:");
                if (clPos != std::string::npos) {
                    contentLen = (size_t)strtoul(hdrs.c_str() + clPos + 15, nullptr, 10);
                }
            }
        }
        if (hdrEnd != std::string::npos && raw.size() >= hdrEnd + 4 + contentLen) {
            break;
        }
    }

    if (hdrEnd == std::string::npos) {
        close(cfd);
        return;
    }

    self.totalHttpRequests += 1;
    std::string firstLine = raw.substr(0, raw.find("\r\n"));
    size_t sp1 = firstLine.find(' ');
    size_t sp2 = (sp1 != std::string::npos) ? firstLine.find(' ', sp1 + 1) : std::string::npos;
    NSString *method = (sp1 != std::string::npos)
                           ? [NSString stringWithUTF8String:firstLine.substr(0, sp1).c_str()]
                           : @"GET";
    NSString *path = (sp1 != std::string::npos && sp2 != std::string::npos)
                         ? [NSString stringWithUTF8String:firstLine.substr(sp1 + 1, sp2 - sp1 - 1).c_str()]
                         : @"/";

    NSDictionary *jsonBody = @{};
    if (contentLen > 0 && raw.size() >= hdrEnd + 4 + contentLen) {
        NSData *bData = [NSData dataWithBytes:raw.data() + hdrEnd + 4 length:contentLen];
        id parsed = [NSJSONSerialization JSONObjectWithData:bData options:0 error:nil];
        if ([parsed isKindOfClass:[NSDictionary class]]) jsonBody = parsed;
    }

    NSString *sid = @"ifarm-standalone";
    NSString *iosVer = [[UIDevice currentDevice] systemVersion] ?: @"15.0";
    CGSize ptSize = [UIScreen mainScreen].bounds.size;

    if ([path isEqualToString:@"/status"]) {
        sendHttpJson(cfd, 200, @{
            @"sessionId": sid,
            @"value": @{
                @"ready": @YES,
                @"state": @"success",
                @"os": @{@"name": @"iOS", @"version": iosVer},
                @"build": @{@"productBundleIdentifier": @"com.ifarm.agent"}
            }
        });
    } else if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/session"]) {
        sendHttpJson(cfd, 200, @{@"sessionId": sid, @"value": @{@"sessionId": sid, @"capabilities": @{}}});
    } else if ([path hasSuffix:@"/window/size"]) {
        sendHttpJson(cfd, 200, @{
            @"sessionId": sid,
            @"value": @{@"width": @((int)llround(ptSize.width)), @"height": @((int)llround(ptSize.height))}
        });
    } else if ([path hasSuffix:@"/screenshot"]) {
        NSData *png = captureScreenJpegOrPng(YES, 100.0, 0.8);
        NSString *b64 = png ? [png base64EncodedStringWithOptions:0] : @"";
        sendHttpJson(cfd, 200, @{@"sessionId": sid, @"value": b64});
    } else if ([path hasSuffix:@"/wda/homescreen"]) {
        g_keyApi.pressButton(0x0C, 0x40, 50); // Home button
        sendHttpJson(cfd, 200, @{@"sessionId": sid, @"value": [NSNull null]});
    } else if ([path hasSuffix:@"/wda/lock"] || [path hasSuffix:@"/wda/unlock"]) {
        g_keyApi.pressButton(0x0C, 0x30, 60); // Power/Lock button
        sendHttpJson(cfd, 200, @{@"sessionId": sid, @"value": [NSNull null]});
    } else if ([path hasSuffix:@"/wda/pressButton"]) {
        NSString *btn = [jsonBody[@"name"] isKindOfClass:[NSString class]] ? [jsonBody[@"name"] lowercaseString] : @"home";
        if ([btn isEqualToString:@"volumeup"]) g_keyApi.pressButton(0x0C, 0xE9, 45);
        else if ([btn isEqualToString:@"volumedown"]) g_keyApi.pressButton(0x0C, 0xEA, 45);
        else if ([btn isEqualToString:@"lock"]) g_keyApi.pressButton(0x0C, 0x30, 55);
        else g_keyApi.pressButton(0x0C, 0x40, 50);
        sendHttpJson(cfd, 200, @{@"sessionId": sid, @"value": [NSNull null]});
    } else if ([path hasSuffix:@"/wda/apps/launch"]) {
        NSString *bid = [jsonBody[@"bundleId"] isKindOfClass:[NSString class]] ? jsonBody[@"bundleId"] : @"";
        BOOL ok = openAppByBundleId(bid);
        sendHttpJson(cfd, ok ? 200 : 500, @{@"sessionId": sid, @"value": ok ? [NSNull null] : @{@"error": @"launch_failed"}});
    } else if ([path hasSuffix:@"/url"]) {
        NSString *u = [jsonBody[@"url"] isKindOfClass:[NSString class]] ? jsonBody[@"url"] : @"";
        openUrlString(u);
        sendHttpJson(cfd, 200, @{@"sessionId": sid, @"value": [NSNull null]});
    } else if ([path hasSuffix:@"/wda/setPasteboard"] || [path hasSuffix:@"/wda/pushPasteboard"]) {
        NSString *b64 = [jsonBody[@"content"] isKindOfClass:[NSString class]] ? jsonBody[@"content"] : @"";
        NSData *d = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
        NSString *txt = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"";
        dispatch_sync(dispatch_get_main_queue(), ^{
            [UIPasteboard generalPasteboard].string = txt ?: @"";
        });
        sendHttpJson(cfd, 200, @{@"sessionId": sid, @"value": [NSNull null]});
    } else if ([path hasSuffix:@"/wda/getPasteboard"] || [path hasSuffix:@"/wda/pullPasteboard"]) {
        __block NSString *txt = @"";
        dispatch_sync(dispatch_get_main_queue(), ^{
            txt = [UIPasteboard generalPasteboard].string ?: @"";
        });
        NSString *b64 = [[txt dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0] ?: @"";
        sendHttpJson(cfd, 200, @{@"sessionId": sid, @"value": b64});
    } else if ([path hasSuffix:@"/appium/settings"]) {
        NSDictionary *st = [jsonBody[@"settings"] isKindOfClass:[NSDictionary class]] ? jsonBody[@"settings"] : @{};
        if (st[@"mjpegServerFramerate"]) _mjpegFps.store(MAX(1, MIN(30, [st[@"mjpegServerFramerate"] intValue])));
        if (st[@"mjpegScalingFactor"]) _mjpegScale.store(MAX(10, MIN(100, [st[@"mjpegScalingFactor"] intValue])));
        if (st[@"mjpegServerScreenshotQuality"]) _mjpegQuality.store(MAX(10, MIN(95, [st[@"mjpegServerScreenshotQuality"] intValue])));
        sendHttpJson(cfd, 200, @{@"sessionId": sid, @"value": st});
    } else if ([path hasSuffix:@"/wda/activeAppInfo"]) {
        sendHttpJson(cfd, 200, @{@"sessionId": sid, @"value": @{@"bundleId": @"com.ifarm.agent", @"pid": @(getpid())}});
    } else {
        sendHttpJson(cfd, 200, @{@"sessionId": sid, @"value": [NSNull null]});
    }
    close(cfd);
}

- (void)mjpegAcceptLoop {
    while (self.running && _mjpegFd >= 0) {
        struct sockaddr_in ca;
        socklen_t clen = sizeof(ca);
        int cfd = accept(_mjpegFd, (struct sockaddr *)&ca, &clen);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            break;
        }
        int one = 1;
        setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
        setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            [self serveMjpegClient:cfd];
        });
    }
}

- (void)serveMjpegClient:(int)cfd {
    char req[1024];
    struct timeval rtv{2, 0};
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &rtv, sizeof(rtv));
    recv(cfd, req, sizeof(req), 0);

    const char *hdr =
        "HTTP/1.1 200 OK\r\n"
        "Content-Type: multipart/x-mixed-replace; boundary=--BoundaryString\r\n"
        "Cache-Control: no-cache\r\n"
        "Connection: close\r\n\r\n";
    sendAll(cfd, hdr, strlen(hdr));

    while (self.running) {
        @autoreleasepool {
            int fps = _mjpegFps.load();
            int scale = _mjpegScale.load();
            int qual = _mjpegQuality.load();
            NSData *jpg = captureScreenJpegOrPng(NO, (CGFloat)scale, (CGFloat)qual / 100.0);
            if (jpg.length > 0) {
                char partHdr[160];
                int plen = snprintf(partHdr, sizeof(partHdr),
                                    "--BoundaryString\r\nContent-Type: image/jpeg\r\nContent-Length: %lu\r\n\r\n",
                                    (unsigned long)jpg.length);
                if (send(cfd, partHdr, (size_t)plen, 0) <= 0) break;
                if (send(cfd, jpg.bytes, jpg.length, 0) <= 0) break;
                if (send(cfd, "\r\n", 2, 0) <= 0) break;
            }
            usleep((useconds_t)(1000000 / MAX(1, fps)));
        }
    }
    close(cfd);
}

@end

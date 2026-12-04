//
//  MenuBridge.m
//  Dylib chạy trong process game (FreeFire), mở HTTP bridge nội bộ cho menu HTML.
//
//  - Server: 127.0.0.1:9899 (chỉ loopback, không lộ ra LAN)
//  - Endpoint: GET /health, POST /patch, POST /write, POST /read
//  - Đọc/ghi memory bằng mach_vm_* trên chính process đang chạy (không cần task_for_pid)
//  - Kèm JS bridge cho WKWebView: MBInstallJSBridge(webView)
//
//  Build: xem Makefile (Theos) hoặc README.md
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>

#import <mach/mach.h>
#import <mach/mach_vm.h>
#import <mach/vm_page_size.h>
#import <mach-o/dyld.h>
#import <dlfcn.h>

#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <string.h>
#import <stdlib.h>
#import <signal.h>

#define MB_PORT 9899
#define MB_MAX_BODY (256 * 1024)

#pragma mark - Image base

// Trả về base (mach_header) của image khớp tên.
// "main" = executable chính; còn lại so khớp chuỗi con trên đường dẫn image.
static uint64_t MBImageBase(NSString *name)
{
    const char *needle = name.length ? name.UTF8String : "main";

    if (strcmp(needle, "main") == 0) {
        return (uint64_t)(uintptr_t)_dyld_get_image_header(0);
    }

    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *path = _dyld_get_image_name(i);
        if (path && strstr(path, needle)) {
            return (uint64_t)(uintptr_t)_dyld_get_image_header(i);
        }
    }
    return 0;
}

static uint64_t MBSlideOfImage(NSString *name)
{
    const char *needle = name.length ? name.UTF8String : "main";
    uint32_t count = _dyld_image_count();

    if (strcmp(needle, "main") == 0) {
        return (uint64_t)_dyld_get_image_vmaddr_slide(0);
    }
    for (uint32_t i = 0; i < count; i++) {
        const char *path = _dyld_get_image_name(i);
        if (path && strstr(path, needle)) {
            return (uint64_t)_dyld_get_image_vmaddr_slide(i);
        }
    }
    return 0;
}

#pragma mark - Memory

static BOOL MBRead(uint64_t addr, void *out, size_t len)
{
    if (!addr || !out || !len) return NO;
    mach_vm_size_t got = 0;
    kern_return_t kr = mach_vm_read_overwrite(mach_task_self(),
                                              (mach_vm_address_t)addr,
                                              (mach_vm_size_t)len,
                                              (mach_vm_address_t)(uintptr_t)out,
                                              &got);
    return (kr == KERN_SUCCESS && got == len);
}

static BOOL MBWrite(uint64_t addr, const void *data, size_t len)
{
    if (!addr || !data || !len) return NO;

    uintptr_t page = (uintptr_t)vm_page_size;
    uint64_t start = addr & ~(page - 1);
    uint64_t end   = (addr + len + page - 1) & ~(page - 1);

    // Cho phép ghi + COW trên page chứa code
    mach_vm_protect(mach_task_self(),
                    (mach_vm_address_t)start,
                    (mach_vm_size_t)(end - start),
                    FALSE,
                    VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE | VM_PROT_COPY);

    kern_return_t kr = mach_vm_write(mach_task_self(),
                                     (mach_vm_address_t)addr,
                                     (vm_offset_t)(uintptr_t)data,
                                     (mach_msg_type_number_t)len);

    if (kr != KERN_SUCCESS) {
        // thử lần nữa sau khi set RWX không COW
        mach_vm_protect(mach_task_self(),
                        (mach_vm_address_t)start,
                        (mach_vm_size_t)(end - start),
                        FALSE,
                        VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE);
        kr = mach_vm_write(mach_task_self(),
                           (mach_vm_address_t)addr,
                           (vm_offset_t)(uintptr_t)data,
                           (mach_msg_type_number_t)len);
    }

    // trả page về RX
    mach_vm_protect(mach_task_self(),
                    (mach_vm_address_t)start,
                    (mach_vm_size_t)(end - start),
                    FALSE,
                    VM_PROT_READ | VM_PROT_EXECUTE);

    return kr == KERN_SUCCESS;
}

#pragma mark - Helpers

static NSData *MBDataFromHex(NSString *input)
{
    if (![input isKindOfClass:[NSString class]]) return nil;

    NSString *s = [input stringByReplacingOccurrencesOfString:@"0x" withString:@""];
    s = [s stringByReplacingOccurrencesOfString:@" " withString:@""];
    s = [s stringByReplacingOccurrencesOfString:@"\n" withString:@""];

    if (!s.length || (s.length % 2) != 0) return nil;

    NSMutableData *out = [NSMutableData dataWithCapacity:s.length / 2];
    for (NSUInteger i = 0; i < s.length; i += 2) {
        NSString *pair = [s substringWithRange:NSMakeRange(i, 2)];
        unsigned int byte = 0;
        NSScanner *sc = [NSScanner scannerWithString:pair];
        if (![sc scanHexInt:&byte]) return nil;
        uint8_t b = (uint8_t)byte;
        [out appendBytes:&b length:1];
    }
    return out;
}

static NSString *MBHex(uint64_t v)
{
    return [NSString stringWithFormat:@"0x%llX", (unsigned long long)v];
}

static uint64_t MBResolve(NSString *image, NSString *offsetHex)
{
    uint64_t off = strtoull(offsetHex.UTF8String ?: "0", NULL, 0);
    if (off >= 0x100000000ULL) {
        // coi là VA tuyệt đối (dùng khi đã tính cả slide)
        return off;
    }
    uint64_t base = MBImageBase(image);
    if (!base) return 0;
    return base + off;
}

#pragma mark - HTTP server

static NSData *MBJSON(NSDictionary *dict, int status)
{
    NSError *err = nil;
    NSData *body = [NSJSONSerialization dataWithJSONObject:dict options:0 error:&err];
    if (!body) body = [@"{\"ok\":false,\"error\":\"json\"}" dataUsingEncoding:NSUTF8StringEncoding];

    NSString *head = [NSString stringWithFormat:
        @"HTTP/1.1 %d %@\r\n"
         "Content-Type: application/json; charset=utf-8\r\n"
         "Content-Length: %lu\r\n"
         "Access-Control-Allow-Origin: *\r\n"
         "Access-Control-Allow-Headers: Content-Type\r\n"
         "Access-Control-Allow-Methods: GET,POST,OPTIONS\r\n"
         "Cache-Control: no-store\r\n"
         "Connection: close\r\n\r\n",
        status,
        (status == 200 ? @"OK" : @"Bad Request"),
        (unsigned long)body.length];

    NSMutableData *resp = [NSMutableData dataWithData:[head dataUsingEncoding:NSUTF8StringEncoding]];
    [resp appendData:body];
    return resp;
}

static NSData *MBReadRequest(int fd, NSString **method, NSString **path)
{
    NSMutableData *buf = [NSMutableData data];
    uint8_t tmp[4096];
    NSInteger headerEnd = -1;
    NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];

    struct timeval tv = { .tv_sec = 5, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    while (headerEnd < 0 && buf.length < 65536) {
        ssize_t n = recv(fd, tmp, sizeof(tmp), 0);
        if (n <= 0) break;
        [buf appendBytes:tmp length:(NSUInteger)n];
        NSRange r = [buf rangeOfData:sep options:0 range:NSMakeRange(0, buf.length)];
        if (r.location != NSNotFound) headerEnd = (NSInteger)(r.location + r.length);
    }
    if (headerEnd < 0) return nil;

    NSString *head = [[NSString alloc] initWithData:[buf subdataWithRange:NSMakeRange(0, (NSUInteger)headerEnd)]
                                           encoding:NSUTF8StringEncoding];
    NSArray<NSString *> *lines = [head componentsSeparatedByString:@"\r\n"];
    NSArray<NSString *> *first = [lines.firstObject componentsSeparatedByString:@" "];
    if (first.count >= 2) {
        if (method) *method = first[0];
        if (path)   *path   = first[1];
    }

    NSInteger contentLength = 0;
    for (NSString *line in lines) {
        if ([line.lowercaseString hasPrefix:@"content-length:"]) {
            contentLength = [[line substringFromIndex:15] integerValue];
        }
    }
    if (contentLength < 0 || contentLength > MB_MAX_BODY) return nil;

    NSMutableData *body = [NSMutableData dataWithData:
        [buf subdataWithRange:NSMakeRange((NSUInteger)headerEnd, buf.length - (NSUInteger)headerEnd)]];

    while ((NSInteger)body.length < contentLength) {
        ssize_t n = recv(fd, tmp, sizeof(tmp), 0);
        if (n <= 0) break;
        [body appendBytes:tmp length:(NSUInteger)n];
    }
    return body;
}

static NSDictionary *MBHandleRoute(NSString *method, NSString *path, NSData *body)
{
    NSMutableDictionary *res = [NSMutableDictionary dictionary];
    res[@"ok"] = @NO;

    BOOL isGet  = [method isEqualToString:@"GET"];
    BOOL isPost = [method isEqualToString:@"POST"];

    if ([path hasPrefix:@"/health"] && isGet) {
        NSMutableDictionary *images = [NSMutableDictionary dictionary];
        uint64_t mainBase = MBImageBase(@"main");
        if (mainBase) images[@"main"] = MBHex(mainBase);

        for (NSString *candidate in @[@"UnityFramework", @"libil2cpp", @"FreeFire"]) {
            uint64_t b = MBImageBase(candidate);
            if (b) images[candidate] = MBHex(b);
        }

        res[@"ok"] = @YES;
        res[@"pid"] = @(getpid());
        res[@"images"] = images;
        res[@"port"] = @(MB_PORT);
        res[@"version"] = @"1.0";
        return res;
    }

    if (!isPost) {
        res[@"error"] = @"method";
        return res;
    }

    NSDictionary *j = nil;
    if (body.length) {
        j = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
    }
    if (![j isKindOfClass:[NSDictionary class]]) {
        res[@"error"] = @"json";
        return res;
    }

    NSString *image  = [j[@"image"] isKindOfClass:[NSString class]] ? j[@"image"] : @"main";
    NSString *offset = [j[@"offset"] isKindOfClass:[NSString class]] ? j[@"offset"] : nil;
    if (!offset) {
        res[@"error"] = @"offset";
        return res;
    }

    uint64_t addr = MBResolve(image, offset);
    if (!addr) {
        res[@"error"] = @"image_not_found";
        res[@"image"] = image;
        return res;
    }
    res[@"addr"] = MBHex(addr);

    if ([path hasPrefix:@"/patch"]) {
        NSData *code = MBDataFromHex(j[@"code"]);
        if (!code.length) {
            res[@"error"] = @"code";
            return res;
        }
        BOOL ok = MBWrite(addr, code.bytes, code.length);
        res[@"ok"] = @(ok);
        if (!ok) res[@"error"] = @"write_failed";
        res[@"bytes"] = @(code.length);
        return res;
    }

    if ([path hasPrefix:@"/write"]) {
        NSString *type = [j[@"type"] isKindOfClass:[NSString class]] ? j[@"type"] : @"float";
        id value = j[@"value"];
        BOOL ok = NO;

        if ([type isEqualToString:@"float"]) {
            float v = [value floatValue];
            ok = MBWrite(addr, &v, sizeof(v));
        } else if ([type isEqualToString:@"double"]) {
            double v = [value doubleValue];
            ok = MBWrite(addr, &v, sizeof(v));
        } else if ([type isEqualToString:@"bool"]) {
            uint8_t v = [value boolValue] ? 1 : 0;
            ok = MBWrite(addr, &v, sizeof(v));
        } else if ([type isEqualToString:@"int64"]) {
            int64_t v = [value longLongValue];
            ok = MBWrite(addr, &v, sizeof(v));
        } else {
            int32_t v = [value intValue];
            ok = MBWrite(addr, &v, sizeof(v));
        }

        res[@"ok"] = @(ok);
        res[@"type"] = type;
        if (!ok) res[@"error"] = @"write_failed";
        return res;
    }

    if ([path hasPrefix:@"/read"]) {
        NSInteger size = [j[@"size"] integerValue];
        if (size <= 0 || size > 256) size = 4;

        uint8_t buf[256] = {0};
        BOOL ok = MBRead(addr, buf, (size_t)size);
        res[@"ok"] = @(ok);
        if (ok) {
            NSMutableString *hexs = [NSMutableString string];
            for (NSInteger i = 0; i < size; i++) [hexs appendFormat:@"%02X", buf[i]];
            res[@"hex"] = hexs;
        } else {
            res[@"error"] = @"read_failed";
        }
        return res;
    }

    res[@"error"] = @"route";
    return res;
}

static void MBHandleClient(int fd)
{
    @autoreleasepool {
        NSString *method = nil, *path = nil;
        NSData *body = MBReadRequest(fd, &method, &path);
        NSData *resp = nil;

        if ([method isEqualToString:@"OPTIONS"]) {
            resp = MBJSON(@{@"ok": @YES}, 200);
        } else if (body != nil || [method isEqualToString:@"GET"]) {
            NSDictionary *out = MBHandleRoute(method ?: @"GET", path ?: @"/", body);
            resp = MBJSON(out, [out[@"ok"] boolValue] ? 200 : 400);
        } else {
            resp = MBJSON(@{@"ok": @NO, @"error": @"request"}, 400);
        }

        if (resp) {
            size_t total = 0;
            const uint8_t *bytes = resp.bytes;
            while (total < resp.length) {
                ssize_t n = send(fd, bytes + total, resp.length - total, 0);
                if (n <= 0) break;
                total += (size_t)n;
            }
        }
        close(fd);
    }
}

static void MBServerLoop(void)
{
    int sfd = socket(AF_INET, SOCK_STREAM, 0);
    if (sfd < 0) return;

    int yes = 1;
    setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(MB_PORT);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (bind(sfd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(sfd);
        return;
    }
    if (listen(sfd, 16) < 0) {
        close(sfd);
        return;
    }

    while (1) {
        int cfd = accept(sfd, NULL, NULL);
        if (cfd < 0) continue;
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            MBHandleClient(cfd);
        });
    }
}

#pragma mark - WKWebView JS bridge (tuỳ chọn)

@interface MBJSHandler : NSObject <WKScriptMessageHandler>
@end

@implementation MBJSHandler

- (void)userContentController:(WKUserContentController *)controller
      didReceiveScriptMessage:(WKScriptMessage *)message
{
    if (![message.body isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *out = MBHandleRoute(@"POST", @"/patch", [NSJSONSerialization dataWithJSONObject:message.body options:0 error:nil]);
    NSLog(@"[MenuBridge] js patch -> %@", out);
}

@end

void MBInstallJSBridge(WKWebView *webView)
{
    if (!webView) return;

    static MBJSHandler *handler = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ handler = [MBJSHandler new]; });

    WKUserContentController *ucc = webView.configuration.userContentController;
    [ucc addScriptMessageHandler:handler name:@"menu"];

    NSString *js =
        @"window.Memory = window.Memory || {};"
         "window.Memory.Patch = function(name, offset, code){"
         "  webkit.messageHandlers.menu.postMessage({cmd:'patch', image:'main', offset:offset, code:code});"
         "};";

    [ucc addUserScript:[[WKUserScript alloc] initWithSource:js
                                              injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                           forMainFrameOnly:YES]];
}

#pragma mark - Entry

__attribute__((constructor))
static void MenuBridgeInit(void)
{
    signal(SIGPIPE, SIG_IGN);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        @autoreleasepool {
            MBServerLoop();
        }
    });
}

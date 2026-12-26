#import "../common/IFarmHidTouchCore.h"
#import "../common/IFarmH264Server.h"
#import "IFarmStandaloneServer.h"

#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>

static NSString *currentLanIP(void) {
    struct ifaddrs *interfaces = NULL;
    NSString *result = @"Chưa có IP LAN/Wi-Fi";
    if (getifaddrs(&interfaces) == 0) {
        for (struct ifaddrs *a = interfaces; a != NULL; a = a->ifa_next) {
            if (!a->ifa_addr || a->ifa_addr->sa_family != AF_INET) continue;
            if ((a->ifa_flags & IFF_UP) == 0 || (a->ifa_flags & IFF_LOOPBACK) != 0) continue;
            NSString *name = [NSString stringWithUTF8String:a->ifa_name];
            if ([name hasPrefix:@"en"]) {
                char ip[INET_ADDRSTRLEN] = {};
                inet_ntop(AF_INET, &((struct sockaddr_in *)a->ifa_addr)->sin_addr, ip, sizeof(ip));
                result = [NSString stringWithUTF8String:ip];
                break;
            }
        }
        freeifaddrs(interfaces);
    }
    return result;
}

@interface IFarmAgentVC : UIViewController
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) NSTimer *timer;
@end

@implementation IFarmAgentVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.95 green:0.97 blue:0.99 alpha:1.0];

    UILabel *title = [[UILabel alloc] init];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = @"iFarm Standalone Agent 24/7";
    title.font = [UIFont boldSystemFontOfSize:22];
    title.textColor = [UIColor colorWithRed:0.08 green:0.48 blue:0.28 alpha:1.0];
    title.textAlignment = NSTextAlignmentCenter;

    UILabel *sub = [[UILabel alloc] init];
    sub.translatesAutoresizingMaskIntoConstraints = NO;
    sub.text = @"Độc lập hoàn toàn (Không cần DDI / testmanagerd)\nGiữ sống 8100 + 9100 + 9101 + 6000 ngay cả khi tắt PC";
    sub.font = [UIFont systemFontOfSize:13];
    sub.textColor = [UIColor colorWithWhite:0.35 alpha:1.0];
    sub.numberOfLines = 0;
    sub.textAlignment = NSTextAlignmentCenter;

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightMedium];
    self.statusLabel.textColor = [UIColor colorWithWhite:0.12 alpha:1.0];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.backgroundColor = [UIColor whiteColor];
    self.statusLabel.layer.cornerRadius = 12;
    self.statusLabel.layer.masksToBounds = YES;

    [self.view addSubview:title];
    [self.view addSubview:sub];
    [self.view addSubview:self.statusLabel];

    [NSLayoutConstraint activateConstraints:@[
        [title.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:24],
        [title.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [title.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [sub.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:8],
        [sub.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [sub.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [self.statusLabel.topAnchor constraintEqualToAnchor:sub.bottomAnchor constant:24],
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [self.statusLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [self.statusLabel.heightAnchor constraintGreaterThanOrEqualToConstant:190]
    ]];

    [self refreshStatus];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:1.5 target:self selector:@selector(refreshStatus) userInfo:nil repeats:YES];
}

- (void)refreshStatus {
    IFarmHidTouchServer *hid = [IFarmHidTouchServer sharedServer];
    IFarmStandaloneServer *api = [IFarmStandaloneServer sharedServer];
    self.statusLabel.text = [NSString stringWithFormat:
        @"  IP thiết bị : %@\n"
         "  API WDA-like: %@ (:%u, req=%llu)\n"
         "  MJPEG Stream: :%u\n"
         "  H.264 HW    : :9101\n"
         "  HID Touch   : %@ (:%u)\n"
         "  SenderID    : 0x%llX (%@)\n"
         "  Touch events: %llu",
        currentLanIP(),
        api.running ? @"ON" : @"OFF", api.httpPort, (unsigned long long)api.totalHttpRequests,
        api.mjpegPort,
        hid.running ? @"ON" : @"OFF", hid.port,
        (unsigned long long)hid.senderID,
        hid.hasRealSenderID ? @"Thật" : @"Chạm màn 1 lần",
        (unsigned long long)hid.totalEventsDispatched];
}

@end

@interface IFarmAgentDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) AVAudioEngine *audioEngine;
@property (nonatomic, strong) AVAudioPlayerNode *silentPlayer;
@property (nonatomic, strong) AVAudioPCMBuffer *silentBuffer;
@property (nonatomic, strong) NSTimer *audioWatchdogTimer;
@property (nonatomic, assign) BOOL audioInterrupted;
@property (nonatomic, assign) BOOL audioObserversRegistered;
@end

@implementation IFarmAgentDelegate

- (void)rebuildSilentAudioEngine {
    @try {
        if (self.silentPlayer) {
            [self.silentPlayer stop];
        }
        if (self.audioEngine) {
            [self.audioEngine stop];
        }
        AVAudioSession *sess = [AVAudioSession sharedInstance];
        [sess setCategory:AVAudioSessionCategoryPlayback
              withOptions:AVAudioSessionCategoryOptionMixWithOthers
                    error:nil];
        [sess setActive:YES error:nil];

        AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:8000.0 channels:1];
        AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:8000];
        buf.frameLength = 8000;
        memset(buf.floatChannelData[0], 0, 8000 * sizeof(float));
        self.silentBuffer = buf;

        self.audioEngine = [[AVAudioEngine alloc] init];
        self.silentPlayer = [[AVAudioPlayerNode alloc] init];
        [self.audioEngine attachNode:self.silentPlayer];
        [self.audioEngine connect:self.silentPlayer to:self.audioEngine.mainMixerNode format:fmt];
        self.audioEngine.mainMixerNode.outputVolume = 0.0f;
        [self.audioEngine startAndReturnError:nil];
        [self.silentPlayer scheduleBuffer:self.silentBuffer atTime:nil options:AVAudioPlayerNodeBufferLoops completionHandler:nil];
        [self.silentPlayer play];
    } @catch (NSException *ex) {
        (void)ex;
    }
}

- (void)ensureSilentAudioRunning {
    if (self.audioInterrupted) return;
    @try {
        if (!self.audioEngine || !self.silentPlayer || !self.silentBuffer) {
            [self rebuildSilentAudioEngine];
            return;
        }
        if (self.audioEngine.isRunning && self.silentPlayer.isPlaying) {
            return; // Đang chạy bình thường -> không làm gì (0% CPU/RAM)
        }
        AVAudioSession *sess = [AVAudioSession sharedInstance];
        [sess setCategory:AVAudioSessionCategoryPlayback
              withOptions:AVAudioSessionCategoryOptionMixWithOthers
                    error:nil];
        [sess setActive:YES error:nil];

        NSError *err = nil;
        if (!self.audioEngine.isRunning) {
            [self.audioEngine startAndReturnError:&err];
        }
        if (err || !self.audioEngine.isRunning) {
            [self rebuildSilentAudioEngine];
            return;
        }
        if (!self.silentPlayer.isPlaying) {
            [self.silentPlayer stop];
            [self.silentPlayer scheduleBuffer:self.silentBuffer atTime:nil options:AVAudioPlayerNodeBufferLoops completionHandler:nil];
            [self.silentPlayer play];
        }
    } @catch (NSException *ex) {
        (void)ex;
    }
}

- (void)handleAudioInterruption:(NSNotification *)note {
    NSDictionary *info = note.userInfo;
    AVAudioSessionInterruptionType type =
        (AVAudioSessionInterruptionType)[info[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    if (type == AVAudioSessionInterruptionTypeBegan) {
        self.audioInterrupted = YES;
    } else if (type == AVAudioSessionInterruptionTypeEnded) {
        self.audioInterrupted = NO;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self ensureSilentAudioRunning];
        });
    }
}

- (void)handleMediaServicesReset:(NSNotification *)note {
    (void)note;
    self.audioInterrupted = NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self rebuildSilentAudioEngine];
    });
}

- (void)startSilentBackgroundKeepAlive {
    [self rebuildSilentAudioEngine];

    if (!self.audioObserversRegistered) {
        self.audioObserversRegistered = YES;
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self
               selector:@selector(handleAudioInterruption:)
                   name:AVAudioSessionInterruptionNotification
                 object:[AVAudioSession sharedInstance]];
        [nc addObserver:self
               selector:@selector(handleMediaServicesReset:)
                   name:AVAudioSessionMediaServicesWereResetNotification
                 object:[AVAudioSession sharedInstance]];
    }

    if (!self.audioWatchdogTimer) {
        self.audioWatchdogTimer = [NSTimer scheduledTimerWithTimeInterval:10.0
                                                                   target:self
                                                                 selector:@selector(ensureSilentAudioRunning)
                                                                 userInfo:nil
                                                                  repeats:YES];
    }
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)application;
    (void)launchOptions;

    [self startSilentBackgroundKeepAlive];
    [[IFarmHidTouchServer sharedServer] startOnPort:6000];
    [[IFarmH264Server sharedServer] startWithPort:9101 fps:30 maxWidth:750 bitrateBps:3200000];
    [[IFarmStandaloneServer sharedServer] startWithHttpPort:8100 mjpegPort:9100];

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[IFarmAgentVC alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([IFarmAgentDelegate class]));
    }
}

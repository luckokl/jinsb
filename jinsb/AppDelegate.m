//  AppDelegate.m
//
//  Keep-alive (added in this fork): silent-audio background mode + heartbeat, FAIL-SAFE by design.
//  - Audio starts only after SpringBoard injection stands (g_rl_ready); before that nothing runs.
//  - If injection drops, the heartbeat throws, audio is interrupted repeatedly, or the system ends our
//    background task, keep-alive stops itself completely (audio off, timer off) instead of fighting.
//  - Re-injection of reopened apps is capped in AppInject.m (2 attempts, 60s cooldown, never launches
//    an app the user closed). No system files are touched; state is in-memory only.
//  This lowers the chance of being suspended/killed in the background; it cannot guarantee it, and it
//  does not change the injection itself or its risks.

#import "AppDelegate.h"
#import <AVFoundation/AVFoundation.h>
#import "AppInject.h"

extern int g_rl_ready;
extern void app_log(const char *line);

@interface KeepAlive : NSObject
+ (instancetype)shared;
- (void)startWatching;
- (void)stop:(NSString *)why;
@end

@implementation KeepAlive {
    AVAudioPlayer *_player;
    NSTimer *_timer;
    UIBackgroundTaskIdentifier _task;
    BOOL _wasReady, _stopped;
    int _audioRestarts, _tickErrors;
}
+ (instancetype)shared { static KeepAlive *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [KeepAlive new]; }); return s; }

- (NSData *)silentWAV {   // 1 second of 8kHz 16-bit mono silence, generated in memory (no file written)
    NSMutableData *d = [NSMutableData dataWithLength:44 + 16000];
    uint8_t *b = d.mutableBytes;
    memcpy(b, "RIFF", 4); *(uint32_t *)(b + 4) = (uint32_t)d.length - 8; memcpy(b + 8, "WAVEfmt ", 8);
    *(uint32_t *)(b + 16) = 16; *(uint16_t *)(b + 20) = 1; *(uint16_t *)(b + 22) = 1;
    *(uint32_t *)(b + 24) = 8000; *(uint32_t *)(b + 28) = 16000; *(uint16_t *)(b + 32) = 2; *(uint16_t *)(b + 34) = 16;
    memcpy(b + 36, "data", 4); *(uint32_t *)(b + 40) = 16000;
    return d;
}
- (BOOL)startAudio {
    @try {
        AVAudioSession *s = AVAudioSession.sharedInstance;
        [s setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
        [s setActive:YES error:nil];
        if (!_player) {
            _player = [[AVAudioPlayer alloc] initWithData:[self silentWAV] error:nil];
            _player.numberOfLoops = -1; _player.volume = 0.0;
        }
        return _player && [_player play];
    } @catch (id e) { return NO; }
}
- (void)stop:(NSString *)why {
    if (_stopped) return; _stopped = YES;
    [_timer invalidate]; _timer = nil;
    [_player stop]; _player = nil;
    @try { [AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil]; } @catch (id e) {}
    if (_task != UIBackgroundTaskInvalid) { [UIApplication.sharedApplication endBackgroundTask:_task]; _task = UIBackgroundTaskInvalid; }
    app_log([[NSString stringWithFormat:@"[KEEPALIVE] stopped: %@", why] UTF8String]);
}
- (void)tick {
    if (_stopped) return;
    @try {
        if (!g_rl_ready) {
            if (_wasReady) [self stop:@"injection no longer stands"];   // injection failed/dropped: stop, do not retry
            return;
        }
        if (!_wasReady) { _wasReady = YES; app_log("[KEEPALIVE] injection stands, starting silent-audio keep-alive"); }
        if (!_player.isPlaying) {
            if (++_audioRestarts > 3) { [self stop:@"audio would not stay playing"]; return; }
            if (![self startAudio]) { [self stop:@"audio failed to start"]; return; }
        } else _audioRestarts = 0;
        if (!app_keepalive_tick()) { [self stop:@"heartbeat reported failure"]; return; }
        _tickErrors = 0;
    } @catch (id e) {
        if (++_tickErrors >= 2) [self stop:@"heartbeat exception"];
    }
}
- (void)startWatching {
    _task = UIBackgroundTaskInvalid;
    __weak KeepAlive *weakSelf = self;
    [NSNotificationCenter.defaultCenter addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *n) {
            if ([n.userInfo[AVAudioSessionInterruptionTypeKey] intValue] == AVAudioSessionInterruptionTypeEnded)
                [weakSelf tick];   // one bounded restart attempt via the normal tick path (capped there)
        }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *n) {
            KeepAlive *s = weakSelf; if (!s || s->_stopped || !g_rl_ready) return;
            if (s->_task == UIBackgroundTaskInvalid)
                s->_task = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"jinsb-keepalive" expirationHandler:^{
                    [weakSelf stop:@"system ended the background task"];   // fail-safe: never fight the system
                }];
            [s tick];
        }];
    _timer = [NSTimer scheduledTimerWithTimeInterval:15 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    _timer.tolerance = 5;
}
@end

@interface AppDelegate ()
@end

@implementation AppDelegate


// Hooks point at this app: without it SpringBoard would crash at the next hooked call, so they are removed first.
- (void)applicationWillTerminate:(UIApplication *)application { [[KeepAlive shared] stop:@"app terminating"]; extern int g_rl_ready; extern void rl_hooks_remove_all(void); if (g_rl_ready) rl_hooks_remove_all(); }

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    signal(SIGTERM, SIG_IGN); static dispatch_source_t term; term = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    dispatch_source_set_event_handler(term, ^{ extern int g_rl_ready; extern void rl_hooks_remove_all(void); if (g_rl_ready) rl_hooks_remove_all(); exit(0); }); dispatch_resume(term);
    [[KeepAlive shared] startWatching];
    return YES;
}


#pragma mark - UISceneSession lifecycle


- (UISceneConfiguration *)application:(UIApplication *)application configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession options:(UISceneConnectionOptions *)options {
    // Called when a new scene session is being created.
    // Use this method to select a configuration to create the new scene with.
    return [[UISceneConfiguration alloc] initWithName:@"Default Configuration" sessionRole:connectingSceneSession.role];
}


- (void)application:(UIApplication *)application didDiscardSceneSessions:(NSSet<UISceneSession *> *)sceneSessions {
    // Called when the user discards a scene session.
    // If any sessions were discarded while the application was not running, this will be called shortly after application:didFinishLaunchingWithOptions.
    // Use this method to release any resources that were specific to the discarded scenes, as they will not return.
}


@end

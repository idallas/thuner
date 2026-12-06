// ThUNER's Now Playing helper: what macOS shows in Control Center as playing (any app or website that reports it),
// read through Apple's private MediaRemote framework.
//
// Since macOS 15.4, MediaRemote only answers Apple-signed processes, so ThUNER doesn't load this itself. It runs
// Apple's /usr/bin/perl and has perl load this library and call ThunerNowPlayingMain (see NowPlayingHelper.swift).
// The helper prints one JSON object per line on stdout whenever what's playing changes, takes commands on stdin
// ("playpause", "next", "previous"), says which of those the playing app takes ("commands"), and exits when stdin closes (ThUNER quit).
//
// Built by Scripts/build-app.sh into Contents/Frameworks/libThunerNowPlaying.dylib.

#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdio.h>
#include <unistd.h>

typedef void (*MRGetInfo)(dispatch_queue_t, void (^)(NSDictionary *));
typedef void (*MRGetPID)(dispatch_queue_t, void (^)(int));
typedef void (*MRGetClient)(dispatch_queue_t, void (^)(id));
typedef NSString *(*MRClientString)(id);
typedef void (*MRGetIsPlaying)(dispatch_queue_t, void (^)(Boolean));
typedef void (*MRRegister)(dispatch_queue_t);
typedef Boolean (*MRSendCommand)(int, NSDictionary *);
typedef void *(*MRGetLocalOrigin)(void);
typedef void (*MRGetSupportedCommands)(void *, dispatch_queue_t, void (^)(NSArray *));
typedef int (*MRCommandInfoGetCommand)(id);
typedef Boolean (*MRCommandInfoGetEnabled)(id);

static MRGetInfo getInfo;
static MRGetPID getPID;
static MRGetIsPlaying getIsPlaying;
static MRGetClient getClient;
static MRClientString clientName, clientBundleID, clientParentBundleID;
static MRSendCommand sendCommand;
static MRGetLocalOrigin getLocalOrigin;
static MRGetSupportedCommands getSupportedCommands;
static MRCommandInfoGetCommand commandInfoCommand;
static MRCommandInfoGetEnabled commandInfoEnabled;
/// What the playing app last said it takes (nil: it didn't say), and whether it was playing.
static NSArray<NSString *> *lastCommands;
static Boolean lastPlaying;
static NSString *lastLine;
static NSString *lastArtworkKey;
static NSData *lastArtworkSeen, *lastArtworkSent;
static BOOL fetchPending;

static void emit(NSDictionary *report) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:report options:0 error:nil];
    if (!json) return;
    fwrite(json.bytes, 1, json.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);
}

static void scheduleFetch(double delay);

/// Who macOS says is playing, as MediaRemote describes the client: its name, bundle ID and the app behind a
/// helper process (Safari's GPU process → Safari). For AirPlay into this Mac the process is Control Center; what
/// the client says about the sender is passed on for ThUNER to name it.
static NSDictionary *describeClient(id client) {
    if (!client) return nil;
    NSMutableDictionary *who = [NSMutableDictionary dictionary];
    if (clientName && clientName(client).length) who[@"name"] = clientName(client);
    if (clientBundleID && clientBundleID(client).length) who[@"bundle"] = clientBundleID(client);
    if (clientParentBundleID && clientParentBundleID(client).length) who[@"parent"] = clientParentBundleID(client);
    return who.count ? who : nil;
}

static void report(int pid, Boolean playing, NSDictionary *info, id client, NSArray<NSString *> *commands);

// MRMediaRemoteCommand numbers for the controls ThUNER has.
static NSString *commandName(int code) {
    switch (code) {
    case 0: return @"play";
    case 1: return @"pause";
    case 2: return @"playpause";
    case 3: return @"stop";
    case 4: return @"next";
    case 5: return @"previous";
    default: return nil;
    }
}

/// The controls the playing app takes, as switched on (KCRW over AirPlay: play and stop, no pause or skipping;
/// Control Center's pause button stops it). Nil if
/// macOS doesn't say.
static void fetchCommands(void (^done)(NSArray<NSString *> *)) {
    if (!getLocalOrigin || !getSupportedCommands || !commandInfoCommand || !commandInfoEnabled) { done(nil); return; }
    getSupportedCommands(getLocalOrigin(), dispatch_get_main_queue(), ^(NSArray *infos) {
        if (![infos isKindOfClass:NSArray.class]) { done(nil); return; }
        NSMutableSet<NSString *> *names = [NSMutableSet set];
        for (id info in infos) {
            NSString *name = commandName(commandInfoCommand(info));
            if (name && commandInfoEnabled(info)) [names addObject:name];
        }
        done([names.allObjects sortedArrayUsingSelector:@selector(compare:)]);
    });
}

static void fetch(void) {
    fetchPending = NO;
    // Separate questions, which can straddle a change (the new app with the old track): after any change,
    // ask again a moment later, and the repeat sets it straight.
    getPID(dispatch_get_main_queue(), ^(int pid) {
        getIsPlaying(dispatch_get_main_queue(), ^(Boolean playing) {
            getInfo(dispatch_get_main_queue(), ^(NSDictionary *info) {
                fetchCommands(^(NSArray<NSString *> *commands) {
                    if (getClient) getClient(dispatch_get_main_queue(), ^(id client) { report(pid, playing, info, client, commands); });
                    else report(pid, playing, info, nil, commands);
                });
            });
        });
    });
}

static void report(int pid, Boolean playing, NSDictionary *info, id client, NSArray<NSString *> *commands) {
    lastCommands = commands;
    lastPlaying = playing;
    NSMutableDictionary *report = [NSMutableDictionary dictionary];
    report[@"playing"] = playing ? @YES : @NO;
    if (commands) report[@"commands"] = commands;
    if (pid > 0) report[@"pid"] = @(pid);
    if (describeClient(client)) report[@"client"] = describeClient(client);
    NSString *(^string)(NSString *) = ^NSString *(NSString *key) {
        id value = info[[@"kMRMediaRemoteNowPlayingInfo" stringByAppendingString:key]];
        return [value isKindOfClass:NSString.class] && [value length] > 0 ? value : nil;
    };
    NSNumber *(^number)(NSString *) = ^NSNumber *(NSString *key) {
        id value = info[[@"kMRMediaRemoteNowPlayingInfo" stringByAppendingString:key]];
        return [value isKindOfClass:NSNumber.class] ? value : nil;
    };
    if (string(@"Title")) report[@"title"] = string(@"Title");
    if (string(@"Artist")) report[@"artist"] = string(@"Artist");
    if (string(@"Album")) report[@"album"] = string(@"Album");
    if (number(@"Duration").doubleValue > 0) report[@"duration"] = number(@"Duration");
    // Anything else said in words (not covers or timing): for AirPlay, where the sender may be named.
    NSMutableDictionary *other = [NSMutableDictionary dictionary];
    NSString *prefix = @"kMRMediaRemoteNowPlayingInfo";
    for (NSString *key in info) {
        if (![key hasPrefix:prefix]) continue;
        NSString *name = [key substringFromIndex:prefix.length];
        if ([@[@"Title", @"Artist", @"Album", @"Duration", @"ElapsedTime", @"PlaybackRate", @"Timestamp"] containsObject:name]
            || [name hasPrefix:@"Artwork"] || [name hasSuffix:@"Identifier"]) continue;
        id value = info[key];
        if ([value isKindOfClass:NSString.class] && [value length] > 0)
            other[name] = [value length] > 120 ? [value substringToIndex:120] : value;
        else if ([value isKindOfClass:NSNumber.class]) other[name] = [value stringValue];
    }
    if (other.count) report[@"other"] = other;

    // Lines repeat for every notification; only pass on real changes (position aside, it always moves). A new
    // cover counts: players (KCRW over AirPlay) change the title first and the cover a moment later.
    id artworkInfo = info[@"kMRMediaRemoteNowPlayingInfoArtworkData"];
    NSData *artwork = [artworkInfo isKindOfClass:NSData.class] && [artworkInfo length] > 0 ? artworkInfo : nil;
    BOOL sameArtwork = artwork == lastArtworkSeen || [artwork isEqualToData:lastArtworkSeen];
    NSData *keyData = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys error:nil];
    NSString *line = [[NSString alloc] initWithData:keyData encoding:NSUTF8StringEncoding];
    if ([line isEqualToString:lastLine] && sameArtwork) return;
    lastLine = line;
    lastArtworkSeen = artwork;
    scheduleFetch(1.0);

    // Where the track is now: elapsed as of the info's timestamp, moved on at its playback rate.
    NSNumber *elapsed = number(@"ElapsedTime");
    if (elapsed) {
        double position = elapsed.doubleValue;
        id stamp = info[@"kMRMediaRemoteNowPlayingInfoTimestamp"];
        if ([stamp isKindOfClass:NSDate.class]) {
            // Paused, it stays where it stopped (the rate can still say 1).
            if (playing) position += -[stamp timeIntervalSinceNow] * number(@"PlaybackRate").doubleValue;
        }
        report[@"position"] = @(position);
    }
    // The cover only when the track or the cover changes, as it can be large. The first report of a new track
    // can still carry the last one's cover, so a later different one is sent too.
    NSString *artworkKey = [NSString stringWithFormat:@"%@|%@|%@", report[@"title"], report[@"artist"], report[@"album"]];
    if (artwork && (![artworkKey isEqualToString:lastArtworkKey] || ![artwork isEqualToData:lastArtworkSent])) {
        lastArtworkKey = artworkKey;
        lastArtworkSent = artwork;
        report[@"artwork"] = [artwork base64EncodedStringWithOptions:0];
    }
    emit(report);
}

/// Notifications come in bursts (info, playing state, app); fetch once they've settled.
static void scheduleFetch(double delay) {
    if (fetchPending) return;
    fetchPending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ fetch(); });
}

static void handleCommand(NSString *command) {
    // MRMediaRemoteCommand: 0 play, 1 pause, 2 toggle play/pause, 3 stop, 4 next, 5 previous.
    int code = [command isEqualToString:@"playpause"] ? 2 : [command isEqualToString:@"next"] ? 4
        : [command isEqualToString:@"previous"] ? 5 : -1;
    if (code < 0) return;
    // An app without the toggle gets the one it takes: pause, or stop for a live stream (KCRW over AirPlay), or play.
    if (code == 2 && lastCommands && ![lastCommands containsObject:@"playpause"]) {
        if (lastPlaying && [lastCommands containsObject:@"pause"]) code = 1;
        else if (lastPlaying && [lastCommands containsObject:@"stop"]) code = 3;
        else if (!lastPlaying && [lastCommands containsObject:@"play"]) code = 0;
    }
    Boolean ok = sendCommand(code, nil);
    emit(@{@"command": command, @"ok": ok ? @YES : @NO});
}

/// Called by perl (as an XS sub, so its arguments are perl's and unused). Never returns.
void ThunerNowPlayingMain(void *interpreter, void *cv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    void *mr = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
    getInfo = mr ? (MRGetInfo)dlsym(mr, "MRMediaRemoteGetNowPlayingInfo") : NULL;
    getPID = mr ? (MRGetPID)dlsym(mr, "MRMediaRemoteGetNowPlayingApplicationPID") : NULL;
    getIsPlaying = mr ? (MRGetIsPlaying)dlsym(mr, "MRMediaRemoteGetNowPlayingApplicationIsPlaying") : NULL;
    sendCommand = mr ? (MRSendCommand)dlsym(mr, "MRMediaRemoteSendCommand") : NULL;
    // Optional: without them the report just has no client.
    getClient = mr ? (MRGetClient)dlsym(mr, "MRMediaRemoteGetNowPlayingClient") : NULL;
    clientName = mr ? (MRClientString)dlsym(mr, "MRNowPlayingClientGetDisplayName") : NULL;
    clientBundleID = mr ? (MRClientString)dlsym(mr, "MRNowPlayingClientGetBundleIdentifier") : NULL;
    clientParentBundleID = mr ? (MRClientString)dlsym(mr, "MRNowPlayingClientGetParentAppBundleIdentifier") : NULL;
    // Optional too: without them every control is offered.
    getLocalOrigin = mr ? (MRGetLocalOrigin)dlsym(mr, "MRMediaRemoteGetLocalOrigin") : NULL;
    getSupportedCommands = mr ? (MRGetSupportedCommands)dlsym(mr, "MRMediaRemoteGetSupportedCommandsForOrigin") : NULL;
    commandInfoCommand = mr ? (MRCommandInfoGetCommand)dlsym(mr, "MRMediaRemoteCommandInfoGetCommand") : NULL;
    commandInfoEnabled = mr ? (MRCommandInfoGetEnabled)dlsym(mr, "MRMediaRemoteCommandInfoGetEnabled") : NULL;
    MRRegister registerForNotifications = mr ? (MRRegister)dlsym(mr, "MRMediaRemoteRegisterForNowPlayingNotifications") : NULL;
    if (!getInfo || !getPID || !getIsPlaying || !sendCommand || !registerForNotifications) {
        emit(@{@"error": @"MediaRemote isn't available"});
        exit(2);
    }

    registerForNotifications(dispatch_get_main_queue());
    for (NSString *name in @[@"kMRMediaRemoteNowPlayingInfoDidChangeNotification",
                             @"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
                             @"kMRMediaRemoteNowPlayingApplicationDidChangeNotification",
                             @"kMRMediaRemoteSupportedCommandsDidChangeNotification"]) {
        [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *note) { scheduleFetch(0.25); }];
    }

    // Commands, one per line; end of input means ThUNER has gone, so go too.
    static NSMutableData *pending;
    pending = [NSMutableData data];
    dispatch_source_t input = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, STDIN_FILENO, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(input, ^{
        char buffer[512];
        ssize_t n = read(STDIN_FILENO, buffer, sizeof buffer);
        if (n <= 0) exit(0);
        [pending appendBytes:buffer length:(NSUInteger)n];
        NSString *text = [[NSString alloc] initWithData:pending encoding:NSUTF8StringEncoding] ?: @"";
        NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
        for (NSUInteger i = 0; i + 1 < lines.count; i++) handleCommand(lines[i]);
        pending = [[lines.lastObject dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    });
    dispatch_resume(input);

    emit(@{@"ready": @YES});
    fetch();
    CFRunLoopRun();
    exit(0);
}

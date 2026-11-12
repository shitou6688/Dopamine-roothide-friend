//
//  appledb.m
//  libgrabkernel2
//
//  Created by Dhinak G on 3/4/24.
//

#import <Foundation/Foundation.h>
#import <sys/utsname.h>
#if !TARGET_OS_OSX
#import <UIKit/UIKit.h>
#endif
#import <sys/sysctl.h>
#import <dispatch/dispatch.h>
#import "utils.h"

#define BASE_URL @"https://api.appledb.dev/ios/"
#define ALL_VERSIONS BASE_URL @"main.json.xz"

static NSArray<NSString *> *hostsNeedingAuth(void) {
    static NSArray<NSString *> *hosts;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        hosts = @[@"adcdownload.apple.com",
                  @"download.developer.apple.com",
                  @"developer.apple.com"];
    });
    return hosts;
}

static inline NSString *apiURLForBuild(NSString *osStr, NSString *build) {
    return [NSString stringWithFormat:@"https://api.appledb.dev/ios/%@;%@.json", osStr, build];
}

// Ported from shitou6688/nhwj (src/appledb.m): one shared session, bounded
// timeouts, retries with backoff, and a semaphore deadline instead of
// DISPATCH_TIME_FOREVER. The friend build's LOG/ERRLOG helpers are kept.
static const NSTimeInterval kApiRequestTimeout = 20.0;
static const NSTimeInterval kApiResourceTimeout = 30.0;
static const int kApiMaxRetries = 2;

static NSURLSession *sharedApiSession(void) {
    static NSURLSession *session = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURLSessionConfiguration *config =
            [NSURLSessionConfiguration defaultSessionConfiguration];
        config.timeoutIntervalForRequest = kApiRequestTimeout;
        config.timeoutIntervalForResource = kApiResourceTimeout;
        config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        config.waitsForConnectivity = NO;
        session = [NSURLSession sessionWithConfiguration:config];
    });
    return session;
}

static NSData *makeSynchronousRequest(NSString *url, NSError **error) {
    LOG("[api] >>> GET %s\n", url.UTF8String);
    if (error) *error = nil;

    __block NSError *lastError = nil;
    for (int attempt = 0; attempt <= kApiMaxRetries; attempt++) {
        if (attempt > 0) {
            LOG("[api] retry %d/%d\n", attempt, kApiMaxRetries);
            [NSThread sleepForTimeInterval:(NSTimeInterval)attempt];
        }

        dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
        __block NSData *data = nil;
        __block NSHTTPURLResponse *httpResp = nil;
        __block NSError *taskError = nil;
        NSDate *start = [NSDate date];

        NSURLSessionDataTask *task =
            [sharedApiSession() dataTaskWithURL:[NSURL URLWithString:url]
            completionHandler:^(NSData *taskData, NSURLResponse *response, NSError *err) {
                data = taskData;
                if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
                    httpResp = (NSHTTPURLResponse *)response;
                }
                taskError = err;
                dispatch_semaphore_signal(semaphore);
            }];
        [task resume];

        dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(kApiResourceTimeout + 5) * NSEC_PER_SEC);
        if (dispatch_semaphore_wait(semaphore, deadline) != 0) {
            [task cancel];
            LOG("[api] <<< TIMEOUT (%.1fs)\n", -[start timeIntervalSinceNow]);
            lastError = [NSError errorWithDomain:NSURLErrorDomain
                                           code:NSURLErrorTimedOut
                                       userInfo:@{NSLocalizedDescriptionKey: @"AppleDB request timed out"}];
            continue;
        }

        NSTimeInterval elapsed = -[start timeIntervalSinceNow];
        if (taskError) {
            LOG("[api] <<< ERROR (%.1fs): %s\n", elapsed,
                taskError.localizedDescription.UTF8String);
            lastError = taskError;
            continue;
        }

        NSInteger status = httpResp ? httpResp.statusCode : 0;
        LOG("[api] <<< HTTP %ld (%.1fs, %lu bytes)\n", (long)status, elapsed,
            (unsigned long)(data ? data.length : 0));
        if (status == 0 || status >= 400) {
            lastError = [NSError errorWithDomain:@"appledb"
                                           code:status
                                       userInfo:@{NSLocalizedDescriptionKey:
                                           [NSString stringWithFormat:@"HTTP %ld", (long)status]}];
            if (status >= 500) continue;
            if (error) *error = lastError;
            return nil;
        }
        if (!data.length) {
            lastError = [NSError errorWithDomain:@"appledb"
                                           code:-1
                                       userInfo:@{NSLocalizedDescriptionKey: @"Empty AppleDB response"}];
            continue;
        }
        return data;
    }

    if (!lastError) {
        lastError = [NSError errorWithDomain:NSURLErrorDomain
                                       code:NSURLErrorTimedOut
                                   userInfo:@{NSLocalizedDescriptionKey: @"AppleDB request timed out"}];
    }
    if (error) *error = lastError;
    return nil;
}

// Returns every usable firmware link, in source preference order, as
// @{@"url": NSString, @"ota": @(BOOL)}. Callers can then fall through
// candidates when a CDN edge or the network breaks one of them.
static NSArray<NSDictionary *> *linksFromSources(NSArray<NSDictionary<NSString *, id> *> *sources, NSString *modelIdentifier) {
    NSMutableArray<NSDictionary *> *links = [NSMutableArray array];
    for (NSDictionary<NSString *, id> *source in sources) {
        if (![source[@"deviceMap"] containsObject:modelIdentifier]) {
            DBGLOG("Skipping source that does not include device: %s\n", [source[@"deviceMap"] componentsJoinedByString:@", "].UTF8String);
            continue;
        }

        if (![@[@"ota", @"ipsw"] containsObject:source[@"type"]]) {
            DBGLOG("Skipping source type: %s\n", [source[@"type"] UTF8String]);
            continue;
        }

        id prerequisiteBuild = source[@"prerequisiteBuild"];
        if ([source[@"type"] isEqualToString:@"ota"] && prerequisiteBuild) {
            // ignore deltas
            DBGLOG("Skipping OTA source with prerequisite build: %s\n", [prerequisiteBuild description].UTF8String);
            continue;
        }

        for (NSDictionary<NSString *, id> *link in source[@"links"]) {
            NSURL *url = [NSURL URLWithString:link[@"url"]];
            if ([hostsNeedingAuth() containsObject:url.host]) {
                DBGLOG("Skipping link that needs authentication: %s\n", url.absoluteString.UTF8String);
                continue;
            }

            if (![link[@"active"] boolValue]) {
                DBGLOG("Skipping inactive link: %s\n", url.absoluteString.UTF8String);
                continue;
            }

            bool isOTA = [source[@"type"] isEqualToString:@"ota"];
            [links addObject:@{@"url": link[@"url"], @"ota": @(isOTA)}];
        }

        if (!links.count) {
            DBGLOG("No suitable links found for source: %s\n", [source[@"name"] UTF8String]);
        }
    }

    return links;
}

static NSArray<NSDictionary *> *firmwareCandidatesFromAll(NSString *osStr,
                                                          NSString *build,
                                                          NSString *modelIdentifier,
                                                          NSError **error) {
    NSError *requestError = nil;
    NSData *compressed = makeSynchronousRequest(ALL_VERSIONS, &requestError);
    if (requestError) {
        ERRLOG("Failed to fetch API data: %s\n", requestError.localizedDescription.UTF8String);
        if (error) *error = requestError;
        return nil;
    }

    NSData *decompressed = [compressed decompressedDataUsingAlgorithm:NSDataCompressionAlgorithmLZMA error:&requestError];
    if (requestError) {
        ERRLOG("Failed to decompress API data: %s\n", requestError.localizedDescription.UTF8String);
        if (error) *error = requestError;
        return nil;
    }

    NSArray *json = [NSJSONSerialization JSONObjectWithData:decompressed options:0 error:&requestError];
    if (requestError) {
        ERRLOG("Failed to parse API data: %s\n", requestError.localizedDescription.UTF8String);
        if (error) *error = requestError;
        return nil;
    }

    for (NSDictionary<NSString *, id> *firmware in json) {
        if ([firmware[@"osStr"] isEqualToString:osStr] && [firmware[@"build"] isEqualToString:build]) {
            NSArray<NSDictionary *> *links = linksFromSources(firmware[@"sources"], modelIdentifier);
            if (!links.count) {
                DBGLOG("No suitable links found for firmware: %s\n", [firmware[@"key"] UTF8String]);
            } else {
                return links;
            }
        }
    }

    return nil;
}

static NSArray<NSDictionary *> *firmwareCandidatesFromDirect(NSString *osStr,
                                                             NSString *build,
                                                             NSString *modelIdentifier,
                                                             NSError **error) {
    NSString *apiURL = apiURLForBuild(osStr, build);
    if (!apiURL) {
        ERRLOG("Failed to get API URL!\n");
        return nil;
    }

    NSError *requestError = nil;
    NSData *data = makeSynchronousRequest(apiURL, &requestError);
    if (requestError) {
        ERRLOG("Failed to fetch API data: %s\n", requestError.localizedDescription.UTF8String);
        if (error) *error = requestError;
        return nil;
    }

    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&requestError];
    if (requestError) {
        ERRLOG("Failed to parse API data: %s\n", requestError.localizedDescription.UTF8String);
        if (error) *error = requestError;
        return nil;
    }

    NSArray<NSDictionary *> *links = linksFromSources(json[@"sources"], modelIdentifier);
    if (!links.count) {
        return nil;
    }

    return links;
}

// Ported from shitou6688/nhwj (src/appledb.m): cache the resolved candidate
// list in memory and in NSUserDefaults. Once AppleDB has been queried
// successfully for this <os>_<build>_<model>, later launches and later
// jailbreaks never need to touch api.appledb.dev again. The cache is written
// as soon as the links are known, so a failed CDN download does not lose it.
static NSArray<NSDictionary *> *s_cachedCandidates = nil;
static NSString *s_cachedCandidatesKey = nil;

static NSString *candidateCacheKey(NSString *osStr, NSString *build,
                                   NSString *modelIdentifier) {
    return [NSString stringWithFormat:@"%@_%@_%@", osStr, build, modelIdentifier];
}

static NSString *candidateDefaultsKey(NSString *cacheKey) {
    return [@"cached_fw_candidates_" stringByAppendingString:cacheKey];
}

static NSArray<NSDictionary *> *readPersistedCandidates(NSString *cacheKey) {
    id stored = [[NSUserDefaults standardUserDefaults]
                    objectForKey:candidateDefaultsKey(cacheKey)];
    if (![stored isKindOfClass:[NSArray class]] || ![stored count]) {
        return nil;
    }
    NSMutableArray<NSDictionary *> *validated = [NSMutableArray array];
    for (id item in (NSArray *)stored) {
        if ([item isKindOfClass:[NSDictionary class]] &&
            [item[@"url"] isKindOfClass:[NSString class]] &&
            [item[@"ota"] isKindOfClass:[NSNumber class]]) {
            [validated addObject:item];
        }
    }
    return validated.count ? validated : nil;
}

static void storeCandidates(NSString *cacheKey,
                            NSArray<NSDictionary *> *candidates) {
    s_cachedCandidates = candidates;
    s_cachedCandidatesKey = cacheKey;
    [[NSUserDefaults standardUserDefaults] setObject:candidates
                                              forKey:candidateDefaultsKey(cacheKey)];
}

NSArray<NSDictionary *> *getFirmwareURLCandidatesFor(NSString *osStr,
                                                      NSString *build,
                                                      NSString *modelIdentifier,
                                                      NSError **error) {
    NSString *cacheKey = candidateCacheKey(osStr, build, modelIdentifier);
    if (error) *error = nil;

    if (s_cachedCandidates.count &&
        [s_cachedCandidatesKey isEqualToString:cacheKey]) {
        LOG("[firmware] in-memory candidate cache hit (%lu links)\n",
            (unsigned long)s_cachedCandidates.count);
        return s_cachedCandidates;
    }

    NSArray<NSDictionary *> *persisted = readPersistedCandidates(cacheKey);
    if (persisted.count) {
        LOG("[firmware] persistent candidate cache hit (%lu links)\n",
            (unsigned long)persisted.count);
        s_cachedCandidates = persisted;
        s_cachedCandidatesKey = cacheKey;
        return persisted;
    }

    NSError *directError = nil;
    NSArray<NSDictionary *> *candidates =
        firmwareCandidatesFromDirect(osStr, build, modelIdentifier, &directError);
    if (!candidates.count) {
        DBGLOG("Failed to get firmware URL from direct API, checking all versions...\n");
        NSError *fallbackError = nil;
        candidates =
            firmwareCandidatesFromAll(osStr, build, modelIdentifier, &fallbackError);
        if (!candidates.count && error) {
            *error = fallbackError ?: directError;
        }
    }

    if (!candidates.count) {
        ERRLOG("Failed to find a firmware URL!\n");
        return nil;
    }

    storeCandidates(cacheKey, candidates);
    return candidates;
}

NSArray<NSDictionary *> *getFirmwareURLCandidates(NSError **error) {
    NSString *osStr = getOsStr();
    NSString *build = getBuild();
    NSString *modelIdentifier = getModelIdentifier();

    if (!osStr || !build || !modelIdentifier) {
        return nil;
    }

    return getFirmwareURLCandidatesFor(osStr, build, modelIdentifier, error);
}

NSString *getFirmwareURLFor(NSString *osStr, NSString *build, NSString *modelIdentifier, bool *isOTA) {
    NSArray<NSDictionary *> *candidates =
        getFirmwareURLCandidatesFor(osStr, build, modelIdentifier, nil);
    if (!candidates.count) {
        return nil;
    }

    if (isOTA) {
        *isOTA = [candidates.firstObject[@"ota"] boolValue];
    }
    LOG("Found firmware URL: %s (OTA: %s)\n", [candidates.firstObject[@"url"] UTF8String], (isOTA && *isOTA) ? "yes" : "no");
    return candidates.firstObject[@"url"];
}

NSString *getFirmwareURL(bool *isOTA) {
    NSString *osStr = getOsStr();
    NSString *build = getBuild();
    NSString *modelIdentifier = getModelIdentifier();

    if (!osStr || !build || !modelIdentifier) {
        return nil;
    }

    return getFirmwareURLFor(osStr, build, modelIdentifier, isOTA);
}

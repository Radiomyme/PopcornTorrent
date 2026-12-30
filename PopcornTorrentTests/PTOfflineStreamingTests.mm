//
//  PTOfflineStreamingTests.mm
//  PopcornTorrent-Tests
//
//  The streamer end to end, offline, in a few seconds: a generated multi-file payload
//  (a "season pack"), its torrent, a libtorrent seeder on 127.0.0.1 and the streamer's
//  shared session made loopback-only (+prepareSharedSessionForLoopbackTestingOnPort:, no
//  tracker, DHT, LSD, UPnP or NAT-PMP). The torrents have no trackers: the test hands the
//  seeder's address to the streamer's torrent (connect_peer), as a tracker would.
//
//  Covers what the internet tests (PopcornTorrentInternetTests) check against public
//  swarms: a .torrent file and a magnet link, a file chosen in a multi-file torrent,
//  resuming from the data kept on disk; and more: the bytes served over HTTP equal the
//  source, file names reach the selection block in UTF-8, a selection of no file fails
//  with PTTorrentStreamerErrorNoFileSelected before anything is downloaded, and a cancel
//  with deleteData deletes the data.
//

#import <XCTest/XCTest.h>
#import <Foundation/Foundation.h>
#import "PTTorrentStreamer.h"
#import "PTSize.h"
#import "PTTorrentStreamer+Protected.h"
#import "PTTorrentsSession.h"
#import "PTTorrentsSession+Testing.h"
#include <libtorrent/session.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/create_torrent.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/bencode.hpp>
#include <libtorrent/address.hpp>
#include <libtorrent/hex.hpp>
#include <algorithm>
#include <fstream>
#include <memory>
#include <string>
#include <vector>

namespace lt = libtorrent;

namespace {

int64_t const kKiB = 1024;
int64_t const kMiB = 1024 * 1024;

/// One file of the generated pack.
struct PackFile {
    NSString *name;
    int64_t size;
};

/// The pack: three episodes (odd sizes: pieces straddle files), one with a non-ASCII name.
std::vector<PackFile> packFiles() {
    return {
        {@"Offline.Show.S01E01.1080p.mkv", 3 * kMiB + 123},
        {@"Offline.Show.S01E02.1080p.mkv", 2 * kMiB + 4567},
        {@"Offline Show S01E03 Épisode spécial.mkv", 1 * kMiB + 89},
        // Tracks, for the audio profile: bigger than its 8 MiB window, so the tail is not in it.
        {@"05 - Offline Track.flac", 12 * kMiB + 11},
        {@"06 - Offline Track.m4a", 12 * kMiB + 7},
        // An album's CUE sheet: a small file fetched next to a stream.
        {@"Offline Album.cue", 1789},
    };
}

/// Deterministic bytes, different for every file.
void fillPattern(std::vector<char>& buffer, uint64_t seed) {
    uint64_t state = seed * 0x9E3779B97F4A7C15ULL + 1;
    for (char& c : buffer) {
        state = state * 6364136223846793005ULL + 1442695040888963407ULL;
        c = char(state >> 56);
    }
}

/// Names compared in one Unicode form: a torrent made from files on an APFS disk holds
/// decomposed names (E + U+0301), one made elsewhere usually precomposed ones.
NSString *nfc(NSString *name) { return name.precomposedStringWithCanonicalMapping; }

/// The index of the file `name` among the torrent's (paths inside the torrent: the pack's
/// folder, then the file), any normalization; else out of range.
int indexOfName(NSArray<NSString *> *names, NSString *name) {
    for (NSUInteger i = 0; i < names.count; i++) {
        if ([nfc(names[i].lastPathComponent) isEqualToString:nfc(name)]) return (int)i;
    }
    return (int)names.count;
}

void spin(double seconds, BOOL (^until)(void)) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while ([end timeIntervalSinceNow] > 0) {
        if (until && until()) return;
        [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
}

/// The regular files under `folder` (none when it is gone).
NSArray<NSString *> *filesUnder(NSString *folder) {
    NSMutableArray<NSString *> *files = [NSMutableArray array];
    for (NSString *sub in [[NSFileManager defaultManager] enumeratorAtPath:folder]) {
        BOOL directory = NO;
        if ([[NSFileManager defaultManager] fileExistsAtPath:[folder stringByAppendingPathComponent:sub] isDirectory:&directory] && !directory)
            [files addObject:sub];
    }
    return files;
}

lt::tcp::endpoint loopback(int port) {
    return lt::tcp::endpoint(lt::make_address("127.0.0.1"), (unsigned short)port);
}

/// What a stream reported.
struct StreamResult {
    __strong NSURL *serverURL = nil;
    __strong NSURL *fileURL = nil;
    __strong NSError *error = nil;
    __strong NSArray<NSString *> *names = nil;
    __strong NSArray<NSNumber *> *sizes = nil;
    BOOL ready = NO;
};

} // namespace

/// A localhost-only seeder (its own libtorrent session).
@interface PTOfflineSeeder : NSObject
@property (nonatomic, readonly) int port;
- (void)seedTorrent:(NSString *)torrentPath savePath:(NSString *)savePath;
- (int64_t)uploadedBytes;
@end

@implementation PTOfflineSeeder {
    std::unique_ptr<lt::session> _session;
    std::vector<lt::torrent_handle> _handles;
}

- (instancetype)init {
    if ((self = [super init])) {
        lt::settings_pack pack;
        pack.set_str(lt::settings_pack::listen_interfaces, "127.0.0.1:0");
        pack.set_bool(lt::settings_pack::enable_dht, false);
        pack.set_bool(lt::settings_pack::enable_lsd, false);
        pack.set_bool(lt::settings_pack::enable_upnp, false);
        pack.set_bool(lt::settings_pack::enable_natpmp, false);
        pack.set_str(lt::settings_pack::dht_bootstrap_nodes, "");
        pack.set_bool(lt::settings_pack::allow_multiple_connections_per_ip, true);
        pack.set_int(lt::settings_pack::alert_mask, 0);
        pack.set_int(lt::settings_pack::min_reconnect_time, 1);
        _session.reset(new lt::session(lt::session_params(std::move(pack))));
        for (int i = 0; i < 250 && _session->listen_port() == 0; i++) usleep(20000);
        _port = _session->listen_port();
    }
    return self;
}

- (void)seedTorrent:(NSString *)torrentPath savePath:(NSString *)savePath {
    lt::add_torrent_params params;
    params.ti = std::make_shared<lt::torrent_info>(std::string(torrentPath.fileSystemRepresentation));
    params.save_path = savePath.fileSystemRepresentation;
    params.flags |= lt::torrent_flags::seed_mode;
    params.flags &= ~lt::torrent_flags::auto_managed;
    params.flags &= ~lt::torrent_flags::paused;
    _handles.push_back(_session->add_torrent(params));
}

- (int64_t)uploadedBytes {
    int64_t total = 0;
    for (auto const& handle : _handles) total += handle.status().total_payload_upload;
    return total;
}

- (void)dealloc {
    _handles.clear();
    _session.reset();
}

@end

/// A localhost-only leecher (its own libtorrent session) that connects to one peer only.
@interface PTOfflineLeecher : NSObject
- (void)leechTorrent:(NSString *)torrentPath savePath:(NSString *)savePath fromPort:(int)port;
- (int64_t)downloadedBytes;
@end

@implementation PTOfflineLeecher {
    std::unique_ptr<lt::session> _session;
    lt::torrent_handle _handle;
}

- (instancetype)init {
    if ((self = [super init])) {
        lt::settings_pack pack;
        pack.set_str(lt::settings_pack::listen_interfaces, "127.0.0.1:0");
        pack.set_bool(lt::settings_pack::enable_dht, false);
        pack.set_bool(lt::settings_pack::enable_lsd, false);
        pack.set_bool(lt::settings_pack::enable_upnp, false);
        pack.set_bool(lt::settings_pack::enable_natpmp, false);
        pack.set_str(lt::settings_pack::dht_bootstrap_nodes, "");
        pack.set_bool(lt::settings_pack::allow_multiple_connections_per_ip, true);
        pack.set_int(lt::settings_pack::alert_mask, 0);
        _session.reset(new lt::session(lt::session_params(std::move(pack))));
    }
    return self;
}

- (void)leechTorrent:(NSString *)torrentPath savePath:(NSString *)savePath fromPort:(int)port {
    lt::add_torrent_params params;
    params.ti = std::make_shared<lt::torrent_info>(std::string(torrentPath.fileSystemRepresentation));
    params.save_path = savePath.fileSystemRepresentation;
    params.flags &= ~lt::torrent_flags::auto_managed;
    params.flags &= ~lt::torrent_flags::paused;
    _handle = _session->add_torrent(params);
    _handle.connect_peer(lt::tcp::endpoint(lt::make_address("127.0.0.1"), std::uint16_t(port)));
}

- (int64_t)downloadedBytes {
    return _handle.is_valid() ? _handle.status().total_payload_download : 0;
}

- (void)dealloc {
    _session.reset();
}

@end

@interface PTOfflineStreamingTests : XCTestCase
@end

static NSString *gWork = nil;           // everything the tests write
static NSString *gPackDir = nil;        // the seeder's copy of the pack
static NSString *gPrivateTorrent = nil; // private (no metadata exchange), for .torrent streams
static NSString *gPublicMagnet = nil;   // the same files in a public torrent, for the magnet test
static PTOfflineSeeder *gSeeder = nil;

@implementation PTOfflineStreamingTests

#pragma mark - Fixture

+ (NSString *)makeTorrentOf:(NSString *)packDir private:(BOOL)isPrivate name:(NSString *)name {
    lt::file_storage storage;
    lt::add_files(storage, packDir.fileSystemRepresentation);
    lt::create_torrent creator(storage, int(64 * kKiB));
    creator.set_priv(isPrivate);
    if (!isPrivate) creator.set_comment("public: metadata exchange for the magnet test");
    lt::set_piece_hashes(creator, packDir.stringByDeletingLastPathComponent.fileSystemRepresentation);
    std::vector<char> bytes;
    lt::bencode(std::back_inserter(bytes), creator.generate());
    NSString *path = [gWork stringByAppendingPathComponent:name];
    std::ofstream out(path.fileSystemRepresentation, std::ios::binary);
    out.write(bytes.data(), (std::streamsize)bytes.size());
    return path;
}

/// `swift test` runs every test target in one process, with one shared session: when the
/// internet tests are asked for (PT_INTERNET_TESTS=1), these tests stay out of the way instead
/// of making that session loopback-only first.
static BOOL PTInternetTestsRequested(void) {
    return [NSProcessInfo.processInfo.environment[@"PT_INTERNET_TESTS"] isEqualToString:@"1"];
}

+ (void)setUp {
    [super setUp];
    if (PTInternetTestsRequested()) return;
    // Before the first +sharedSession: the streamer's session listens on 127.0.0.1 only.
    [PTTorrentsSession prepareSharedSessionForLoopbackTestingOnPort:0];

    gWork = [NSTemporaryDirectory() stringByAppendingPathComponent:
             [NSString stringWithFormat:@"PopcornTorrentTests-%d", getpid()]];
    [[NSFileManager defaultManager] removeItemAtPath:gWork error:nil];
    gPackDir = [gWork stringByAppendingPathComponent:@"seed/Offline.Show.S01.COMPLETE"];
    [[NSFileManager defaultManager] createDirectoryAtPath:gPackDir withIntermediateDirectories:YES attributes:nil error:nil];
    uint64_t seed = 1;
    for (PackFile const& file : packFiles()) {
        std::vector<char> bytes((size_t)file.size);
        fillPattern(bytes, seed++);
        NSString *path = [gPackDir stringByAppendingPathComponent:file.name];
        std::ofstream out(path.fileSystemRepresentation, std::ios::binary);
        out.write(bytes.data(), (std::streamsize)bytes.size());
    }
    gPrivateTorrent = [self makeTorrentOf:gPackDir private:YES name:@"pack-private.torrent"];
    NSString *publicTorrent = [self makeTorrentOf:gPackDir private:NO name:@"pack-public.torrent"];
    lt::torrent_info publicInfo(std::string(publicTorrent.fileSystemRepresentation));
    std::string const hex = lt::aux::to_hex(publicInfo.info_hash());
    // No tracker: the peer is handed over by the test (connect_peer).
    gPublicMagnet = [NSString stringWithFormat:@"magnet:?xt=urn:btih:%s&dn=Offline.Show.S01.COMPLETE", hex.c_str()];

    gSeeder = [[PTOfflineSeeder alloc] init];
    NSString *seedRoot = gPackDir.stringByDeletingLastPathComponent;
    [gSeeder seedTorrent:gPrivateTorrent savePath:seedRoot];
    [gSeeder seedTorrent:publicTorrent savePath:seedRoot];
}

+ (void)tearDown {
    gSeeder = nil;
    [[NSFileManager defaultManager] removeItemAtPath:gWork error:nil];
    [super tearDown];
}

- (BOOL)setUpWithError:(NSError *__autoreleasing *)error {
    if (![super setUpWithError:error]) return NO;
    if (PTInternetTestsRequested()) {
        XCTSkip(@"PT_INTERNET_TESTS=1: the shared session is the internet tests' (run these without it)");
    }
    self.continueAfterFailure = NO;
    XCTAssertGreaterThan(gSeeder.port, 0, @"the seeder listens on 127.0.0.1");
    return YES;
}

#pragma mark - Helpers

- (NSString *)streamDirectory {
    NSString *name = [self.name stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"-[]"]];
    name = [name stringByReplacingOccurrencesOfString:@" " withString:@"_"];
    return [gWork stringByAppendingPathComponent:[@"streams/" stringByAppendingString:name]];
}

/// Starts a stream; `choose` picks the file from the names the streamer hands over.
- (PTTorrentStreamer *)stream:(NSString *)torrentOrMagnet
                    directory:(NSString *)directory
                       result:(std::shared_ptr<StreamResult>)result
                       choose:(int (^)(NSArray<NSString *> *names))choose {
    PTTorrentStreamer *streamer = [[PTTorrentStreamer alloc] init];
    streamer.downloadDirectoryOverride = directory;
    [streamer startStreamingFromMultiTorrentFileOrMagnetLink:torrentOrMagnet
        progress:^(PTTorrentStatus status) {}
        readyToPlay:^(NSURL *serverURL, NSURL *fileURL) {
            result->serverURL = serverURL;
            result->fileURL = fileURL;
            result->ready = YES;
        }
        failure:^(NSError *error) { result->error = error; }
        selectFileToStream:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) {
            result->names = names;
            result->sizes = sizes;
            return choose(names);
        }];
    return streamer;
}

/// Spins until the stream is ready or failed, telling its torrent about the seeder.
- (void)waitFor:(PTTorrentStreamer *)streamer result:(std::shared_ptr<StreamResult>)result seconds:(double)seconds {
    int const port = gSeeder.port;
    spin(seconds, ^BOOL {
        lt::torrent_handle handle = streamer.torrentHandle;
        if (handle.is_valid() && handle.status().num_peers == 0) handle.connect_peer(loopback(port));
        return result->ready || result->error != nil;
    });
}

- (NSData *)sourceBytesOf:(NSString *)name offset:(int64_t)offset length:(int64_t)length {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:[gPackDir stringByAppendingPathComponent:name]];
    [handle seekToFileOffset:(unsigned long long)offset];
    NSData *data = [handle readDataOfLength:(NSUInteger)length];
    [handle closeFile];
    return data;
}

/// GET with a Range header through the streamer's HTTP server (run loop spun).
- (NSData *)get:(NSURL *)serverURL offset:(int64_t)offset length:(int64_t)length status:(NSInteger *)status {
    NSString *url = [NSString stringWithFormat:@"http://127.0.0.1:%@/video", serverURL.port];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    [request setValue:[NSString stringWithFormat:@"bytes=%lld-%lld", offset, offset + length - 1] forHTTPHeaderField:@"Range"];
    request.timeoutInterval = 10;
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.connectionProxyDictionary = @{};
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];
    __block NSData *body = nil;
    __block NSInteger code = 0;
    __block BOOL done = NO;
    [[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        code = error ? -1 : ((NSHTTPURLResponse *)response).statusCode;
        body = data;
        done = YES;
    }] resume];
    spin(15, ^BOOL { return done; });
    [session invalidateAndCancel];
    if (status) *status = code;
    return body;
}

/// The head, a range across two pieces in the middle and the tail, compared with the source.
- (void)checkServedBytesOf:(NSString *)name size:(int64_t)size server:(NSURL *)serverURL {
    int64_t const middle = size / 2 - 1000;
    int64_t const ranges[3][2] = {{0, 64 * kKiB}, {middle, 70 * kKiB}, {size - 5000, 5000}};
    for (auto const& range : ranges) {
        NSInteger status = 0;
        NSData *served = [self get:serverURL offset:range[0] length:range[1] status:&status];
        XCTAssertEqual(status, 206, @"%@ [%lld, +%lld): HTTP %ld", name, range[0], range[1], (long)status);
        XCTAssertEqualObjects(served, [self sourceBytesOf:name offset:range[0] length:range[1]],
                              @"%@ [%lld, +%lld): the bytes served are the source's", name, range[0], range[1]);
    }
}

- (void)cancel:(PTTorrentStreamer *)streamer deleteData:(BOOL)deleteData {
    [streamer cancelStreamingAndDeleteData:deleteData];
    spin(0.3, nil); // the deletion runs on the session's queue
}

#pragma mark - Tests

/// A .torrent file of a season pack: the episode chosen is the one streamed, with its bytes.
- (void)testTorrentFileStreamsTheChosenFileOfAPack {
    auto result = std::make_shared<StreamResult>();
    NSString *directory = [self streamDirectory];
    NSString *wanted = packFiles()[1].name;
    PTTorrentStreamer *streamer = [self stream:gPrivateTorrent directory:directory result:result
                                        choose:^int(NSArray<NSString *> *names) { return indexOfName(names, wanted); }];
    [self waitFor:streamer result:result seconds:20];
    XCTAssertNil(result->error, @"failure: %@", result->error);
    XCTAssertTrue(result->ready, @"ready to play within 20 s");

    XCTAssertEqual(result->names.count, packFiles().size(), @"every file of the pack: %@", result->names);
    for (PackFile const& file : packFiles()) {
        int const index = indexOfName(result->names, file.name);
        XCTAssertLessThan(index, (int)result->names.count, @"%@ among %@ (UTF-8 names)", file.name, result->names);
        if (index >= (int)result->names.count) continue;
        XCTAssertEqual(result->sizes[index].longLongValue, file.size, @"%@: its size", file.name);
        // The selection gets each file's path inside the torrent: the pack's folder names the
        // season of files numbered by folder ("Season 2/01.mkv").
        XCTAssertEqualObjects(nfc(result->names[index]), nfc([@"Offline.Show.S01.COMPLETE/" stringByAppendingString:file.name]));
    }
    XCTAssertEqualObjects(nfc(result->fileURL.lastPathComponent), nfc(wanted), @"the chosen file is streamed");
    // The file's path in the torrent: the pack's folder, then the episode.
    XCTAssertEqualObjects(nfc(streamer.fileName), nfc([@"Offline.Show.S01.COMPLETE/" stringByAppendingString:wanted]));
    [self checkServedBytesOf:wanted size:packFiles()[1].size server:result->serverURL];

    NSString *folder = streamer.savePath;
    XCTAssertGreaterThan(filesUnder(folder).count, 0u);
    [self cancel:streamer deleteData:YES];
    spin(5, ^BOOL { return filesUnder(folder).count == 0; });
    // Nothing of the torrent is left. (The folder itself can stay behind, empty: the
    // streamer removes it while libtorrent may still be writing into it.)
    XCTAssertEqual(filesUnder(folder).count, 0u, @"cancel with deleteData deletes the data; left: %@", filesUnder(folder));
}

/// A magnet link without trackers: the metadata comes from the peer, then the chosen file.
- (void)testMagnetLinkGetsTheMetadataFromThePeer {
    auto result = std::make_shared<StreamResult>();
    NSString *wanted = packFiles()[2].name; // the non-ASCII name
    PTTorrentStreamer *streamer = [self stream:gPublicMagnet directory:[self streamDirectory] result:result
                                        choose:^int(NSArray<NSString *> *names) { return indexOfName(names, wanted); }];
    [self waitFor:streamer result:result seconds:20];
    XCTAssertNil(result->error, @"failure: %@", result->error);
    XCTAssertTrue(result->ready, @"ready to play within 20 s");
    XCTAssertTrue(streamer.hasMetadata);
    XCTAssertEqual(result->names.count, packFiles().size());
    XCTAssertEqualObjects(nfc(result->fileURL.lastPathComponent), nfc(wanted));
    [self checkServedBytesOf:wanted size:packFiles()[2].size server:result->serverURL];
    [self cancel:streamer deleteData:YES];
}

/// Stopped without deleting, the same episode streamed again starts from the data on disk.
- (void)testAStreamStartedAgainResumesFromTheDataKept {
    NSString *directory = [self streamDirectory];
    NSString *wanted = packFiles()[0].name;
    int (^choose)(NSArray<NSString *> *) = ^int(NSArray<NSString *> *names) { return indexOfName(names, wanted); };

    auto first = std::make_shared<StreamResult>();
    PTTorrentStreamer *streamer = [self stream:gPrivateTorrent directory:directory result:first choose:choose];
    [self waitFor:streamer result:first seconds:20];
    XCTAssertTrue(first->ready, @"first stream ready: %@", first->error);
    // The whole episode on disk before stopping (a few MiB over loopback).
    spin(10, ^BOOL { return streamer.isFileComplete; });
    XCTAssertTrue(streamer.isFileComplete, @"the episode downloaded in full");
    [self cancel:streamer deleteData:NO];
    int64_t const uploadedBefore = [gSeeder uploadedBytes];

    auto second = std::make_shared<StreamResult>();
    PTTorrentStreamer *again = [self stream:gPrivateTorrent directory:directory result:second choose:choose];
    // No connect_peer this time: the data on disk must be enough.
    spin(20, ^BOOL { return second->ready || second->error != nil; });
    XCTAssertNil(second->error, @"failure: %@", second->error);
    XCTAssertTrue(second->ready, @"ready again from the data kept, without a peer");
    XCTAssertEqualObjects(nfc(second->fileURL.lastPathComponent), nfc(wanted));
    XCTAssertLessThan([gSeeder uploadedBytes] - uploadedBefore, 64 * kKiB, @"nothing downloaded again");
    [self checkServedBytesOf:wanted size:packFiles()[0].size server:second->serverURL];
    [self cancel:again deleteData:YES];
}

/// An album's next track: the stream switches to another file of the same torrent in place,
/// same torrent handle (no second add, no metadata again), and serves the new file's bytes.
- (void)testSwitchingToAnotherFileKeepsTheTorrent {
    NSString *first = packFiles()[0].name;
    NSString *second = packFiles()[1].name;
    auto result = std::make_shared<StreamResult>();
    PTTorrentStreamer *streamer = [self stream:gPublicMagnet directory:[self streamDirectory] result:result
                                        choose:^int(NSArray<NSString *> *names) { return indexOfName(names, first); }];
    [self waitFor:streamer result:result seconds:20];
    XCTAssertTrue(result->ready, @"first file ready: %@", result->error);
    XCTAssertEqual(streamer.torrentFileNames.count, packFiles().size());
    XCTAssertEqual(streamer.streamedFileIndex, indexOfName(streamer.torrentFileNames, first));
    lt::sha1_hash const hash = streamer.torrentHandle.info_hash();

    // A selection that picks nothing: refused, the first file goes on streaming.
    NSError *error = nil;
    BOOL switched = [streamer switchToFileWithSelection:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) {
        return PTTorrentStreamerNoFileIndex;
    } readyToPlay:^(NSURL *u, NSURL *f) {} failure:nil error:&error];
    XCTAssertFalse(switched);
    XCTAssertEqual(error.code, PTTorrentStreamerErrorNoFileSelected);
    [self checkServedBytesOf:first size:packFiles()[0].size server:result->serverURL];

    auto next = std::make_shared<StreamResult>();
    switched = [streamer switchToFileWithSelection:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) {
        next->names = names;
        return indexOfName(names, second);
    } readyToPlay:^(NSURL *serverURL, NSURL *fileURL) {
        next->serverURL = serverURL;
        next->fileURL = fileURL;
        next->ready = YES;
    } failure:^(NSError *e) { next->error = e; } error:&error];
    XCTAssertTrue(switched, @"%@", error);
    [self waitFor:streamer result:next seconds:20];
    XCTAssertNil(next->error, @"failure: %@", next->error);
    XCTAssertTrue(next->ready, @"second file ready within 20 s");
    XCTAssertTrue(streamer.torrentHandle.is_valid());
    XCTAssertTrue(streamer.torrentHandle.info_hash() == hash, @"the same torrent, not added again");
    XCTAssertEqual(next->names.count, packFiles().size());
    XCTAssertEqualObjects(nfc(next->fileURL.lastPathComponent), nfc(second));
    XCTAssertEqualObjects(nfc(streamer.fileName.lastPathComponent), nfc(second));
    XCTAssertEqual(streamer.fileSize.longLongValue, packFiles()[1].size);
    [self checkServedBytesOf:second size:packFiles()[1].size server:next->serverURL];

    // And back to the first track: its data is still on disk.
    auto back = std::make_shared<StreamResult>();
    switched = [streamer switchToFileWithSelection:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) {
        return indexOfName(names, first);
    } readyToPlay:^(NSURL *serverURL, NSURL *fileURL) {
        back->serverURL = serverURL;
        back->ready = YES;
    } failure:^(NSError *e) { back->error = e; } error:&error];
    XCTAssertTrue(switched, @"%@", error);
    [self waitFor:streamer result:back seconds:20];
    XCTAssertTrue(back->ready, @"first file ready again: %@", back->error);
    [self checkServedBytesOf:first size:packFiles()[0].size server:back->serverURL];
    [self cancel:streamer deleteData:YES];
}

/// The next track prefetched while the current one plays: its file fills in on disk (the real
/// file, not libtorrent's part file), and the switch to it is ready from that data.
- (void)testPrefetchedFileIsOnDiskForTheSwitch {
    NSString *current = packFiles()[2].name;
    NSString *upcoming = packFiles()[0].name;
    auto result = std::make_shared<StreamResult>();
    PTTorrentStreamer *streamer = [self stream:gPublicMagnet directory:[self streamDirectory] result:result
                                        choose:^int(NSArray<NSString *> *names) { return indexOfName(names, current); }];
    [self waitFor:streamer result:result seconds:20];
    XCTAssertTrue(result->ready, @"%@", result->error);
    int const upcomingIndex = indexOfName(streamer.torrentFileNames, upcoming);
    [streamer prefetchFileAtIndex:upcomingIndex];

    NSString *upcomingPath = [streamer.savePath stringByAppendingPathComponent:streamer.torrentFileNames[upcomingIndex]];
    int const port = gSeeder.port;
    __block NSData *onDisk = nil;
    spin(20, ^BOOL {
        lt::torrent_handle handle = streamer.torrentHandle;
        if (handle.is_valid() && handle.status().num_peers == 0) handle.connect_peer(loopback(port));
        handle.flush_cache();
        NSFileHandle *file = [NSFileHandle fileHandleForReadingAtPath:upcomingPath];
        onDisk = [file readDataOfLength:(NSUInteger)(64 * kKiB)];
        [file closeFile];
        return [onDisk isEqualToData:[self sourceBytesOf:upcoming offset:0 length:64 * kKiB]];
    });
    XCTAssertEqualObjects(onDisk, [self sourceBytesOf:upcoming offset:0 length:64 * kKiB],
                          @"the prefetched file's start is in the file itself");

    auto next = std::make_shared<StreamResult>();
    NSError *error = nil;
    BOOL const switched = [streamer switchToFileWithSelection:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) {
        return indexOfName(names, upcoming);
    } readyToPlay:^(NSURL *serverURL, NSURL *fileURL) {
        next->serverURL = serverURL;
        next->ready = YES;
    } failure:^(NSError *e) { next->error = e; } error:&error];
    XCTAssertTrue(switched, @"%@", error);
    [self waitFor:streamer result:next seconds:20];
    XCTAssertTrue(next->ready, @"%@", next->error);
    [self checkServedBytesOf:upcoming size:packFiles()[0].size server:next->serverURL];
    [self cancel:streamer deleteData:YES];
}

/// A magnet stopped without deleting keeps its metadata in the resume data: started again with
/// no peer at all, it knows its files at once and is ready from the data on disk.
- (void)testAMagnetStartedAgainKeepsItsMetadata {
    NSString *directory = [self streamDirectory];
    NSString *wanted = packFiles()[1].name;
    int (^choose)(NSArray<NSString *> *) = ^int(NSArray<NSString *> *names) { return indexOfName(names, wanted); };

    auto first = std::make_shared<StreamResult>();
    PTTorrentStreamer *streamer = [self stream:gPublicMagnet directory:directory result:first choose:choose];
    [self waitFor:streamer result:first seconds:20];
    XCTAssertTrue(first->ready, @"%@", first->error);
    spin(10, ^BOOL { return streamer.isFileComplete; });
    XCTAssertTrue(streamer.isFileComplete);
    NSString *resumeFile = [streamer.savePath stringByAppendingPathComponent:@"resumeData.fastresume"];
    [self cancel:streamer deleteData:NO];
    spin(5, ^BOOL { return [[NSFileManager defaultManager] fileExistsAtPath:resumeFile]; });
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:resumeFile], @"resume data written");
    // The seeder may reconnect by itself and hand the metadata over: check the file itself.
    NSData *resume = [NSData dataWithContentsOfFile:resumeFile];
    lt::error_code ec;
    lt::add_torrent_params const resumed = lt::read_resume_data(
        lt::span<char const>(static_cast<char const *>(resume.bytes), (std::ptrdiff_t)resume.length), ec);
    XCTAssertFalse(ec, @"%s", ec.message().c_str());
    XCTAssertTrue(resumed.ti && resumed.ti->is_valid(), @"the resume data holds the torrent's metadata");
    XCTAssertEqual(resumed.ti ? resumed.ti->num_files() : 0, (int)packFiles().size());

    auto second = std::make_shared<StreamResult>();
    PTTorrentStreamer *again = [self stream:gPublicMagnet directory:directory result:second choose:choose];
    // No connect_peer: without the metadata in the resume data this would never get ready.
    spin(15, ^BOOL { return second->ready || second->error != nil; });
    XCTAssertNil(second->error, @"failure: %@", second->error);
    XCTAssertTrue(again.hasMetadata, @"the metadata came from the resume data");
    XCTAssertTrue(second->ready, @"ready from the data on disk, without a peer");
    [self checkServedBytesOf:wanted size:packFiles()[1].size server:second->serverURL];
    [self cancel:again deleteData:YES];
}

/// A playlist's next track from another torrent, prepared while the current one plays: two
/// streams of two torrents run side by side, each with its own server, the prepared one under a
/// rate limit lifted when it becomes the one played.
- (void)testTwoTorrentsStreamSideBySide {
    NSString *playing = packFiles()[0].name;
    NSString *upcoming = packFiles()[1].name;
    auto current = std::make_shared<StreamResult>();
    PTTorrentStreamer *streamer = [self stream:gPrivateTorrent directory:[self streamDirectory] result:current
                                        choose:^int(NSArray<NSString *> *names) { return indexOfName(names, playing); }];
    [self waitFor:streamer result:current seconds:20];
    XCTAssertTrue(current->ready, @"%@", current->error);

    auto prepared = std::make_shared<StreamResult>();
    PTTorrentStreamer *next = [[PTTorrentStreamer alloc] init];
    next.downloadDirectoryOverride = [[self streamDirectory] stringByAppendingPathComponent:@"next"];
    next.downloadRateLimit = 256 * kKiB;
    [next startStreamingFromMultiTorrentFileOrMagnetLink:gPublicMagnet
        progress:^(PTTorrentStatus status) {}
        readyToPlay:^(NSURL *serverURL, NSURL *fileURL) {
            prepared->serverURL = serverURL;
            prepared->fileURL = fileURL;
            prepared->ready = YES;
        }
        failure:^(NSError *error) { prepared->error = error; }
        selectFileToStream:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) { return indexOfName(names, upcoming); }];
    XCTAssertEqual(next.torrentHandle.download_limit(), int(256 * kKiB), @"the limit is applied when the torrent is added");
    [self waitFor:next result:prepared seconds:20];
    XCTAssertTrue(prepared->ready, @"the prepared stream gets ready next to the one playing: %@", prepared->error);
    XCTAssertFalse(streamer.torrentHandle.info_hash() == next.torrentHandle.info_hash(), @"two torrents");
    XCTAssertNotEqualObjects(current->serverURL.port, prepared->serverURL.port, @"one server each");

    // Both serve their own file at the same time.
    [self checkServedBytesOf:playing size:packFiles()[0].size server:current->serverURL];
    [self checkServedBytesOf:upcoming size:packFiles()[1].size server:prepared->serverURL];

    // The prepared stream becomes the one played: no limit any more; the other one stops.
    next.downloadRateLimit = 0;
    XCTAssertEqual(next.torrentHandle.download_limit(), 0);
    [self cancel:streamer deleteData:YES];
    [self checkServedBytesOf:upcoming size:packFiles()[1].size server:prepared->serverURL];
    [self cancel:next deleteData:YES];
}

/// A cache keyed by info-hash: with `directoryName` set, the same torrent named by another
/// magnet (another display name) finds its folder and its data again.
- (void)testDirectoryNameFindsTheDataWhateverTheMagnet {
    NSString *directory = [self streamDirectory];
    NSString *wanted = packFiles()[2].name;
    NSString *folder = @"B5F0CACHEKEY";
    int (^choose)(NSArray<NSString *> *) = ^int(NSArray<NSString *> *names) { return indexOfName(names, wanted); };

    auto first = std::make_shared<StreamResult>();
    PTTorrentStreamer *streamer = [[PTTorrentStreamer alloc] init];
    streamer.downloadDirectoryOverride = directory;
    streamer.directoryName = folder;
    [streamer startStreamingFromMultiTorrentFileOrMagnetLink:gPublicMagnet progress:^(PTTorrentStatus s) {}
        readyToPlay:^(NSURL *u, NSURL *f) { first->serverURL = u; first->ready = YES; }
        failure:^(NSError *e) { first->error = e; }
        selectFileToStream:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) { return choose(names); }];
    [self waitFor:streamer result:first seconds:20];
    XCTAssertTrue(first->ready, @"%@", first->error);
    XCTAssertEqualObjects(streamer.savePath, [directory stringByAppendingPathComponent:folder]);
    spin(10, ^BOOL { return streamer.isFileComplete; });
    XCTAssertTrue(streamer.isFileComplete);
    [self cancel:streamer deleteData:NO];
    int64_t const uploadedBefore = [gSeeder uploadedBytes];

    auto second = std::make_shared<StreamResult>();
    PTTorrentStreamer *again = [[PTTorrentStreamer alloc] init];
    again.downloadDirectoryOverride = directory;
    again.directoryName = folder;
    NSString *otherMagnet = [[gPublicMagnet componentsSeparatedByString:@"&dn="].firstObject
                             stringByAppendingString:@"&dn=Another%20Name%20%5BFLAC%5D"];
    [again startStreamingFromMultiTorrentFileOrMagnetLink:otherMagnet progress:^(PTTorrentStatus s) {}
        readyToPlay:^(NSURL *u, NSURL *f) { second->serverURL = u; second->ready = YES; }
        failure:^(NSError *e) { second->error = e; }
        selectFileToStream:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) { return choose(names); }];
    spin(15, ^BOOL { return second->ready || second->error != nil; });
    XCTAssertNil(second->error, @"%@", second->error);
    XCTAssertTrue(second->ready, @"ready from the data in the same folder");
    XCTAssertEqualObjects(again.savePath, [directory stringByAppendingPathComponent:folder]);
    XCTAssertLessThan([gSeeder uploadedBytes] - uploadedBefore, 64 * kKiB, @"nothing downloaded again");
    [self checkServedBytesOf:wanted size:packFiles()[2].size server:second->serverURL];
    [self cancel:again deleteData:YES];
}

/// The suspension detector: a late tick (the app was suspended, paused in the background)
/// reopens the network; a stream running goes on, and gets new data from the peer afterwards.
- (void)testASuspensionReopensTheNetworkAndTheStreamGoesOn {
    PTTorrentsSession *session = [PTTorrentsSession sharedSession];
    NSInteger const before = [session networkReopenCountForTesting];
    XCTAssertFalse([session noteMainQueueTickAfterGapForTesting:5], @"an ordinary tick");
    XCTAssertFalse([session noteMainQueueTickAfterGapForTesting:59]);
    XCTAssertEqual([session networkReopenCountForTesting], before);

    NSString *first = packFiles()[0].name;
    NSString *second = packFiles()[2].name;
    auto result = std::make_shared<StreamResult>();
    PTTorrentStreamer *streamer = [self stream:gPublicMagnet directory:[self streamDirectory] result:result
                                        choose:^int(NSArray<NSString *> *names) { return indexOfName(names, first); }];
    [self waitFor:streamer result:result seconds:20];
    XCTAssertTrue(result->ready, @"%@", result->error);

    XCTAssertTrue([session noteMainQueueTickAfterGapForTesting:180], @"three minutes suspended");
    XCTAssertEqual([session networkReopenCountForTesting], before + 1);
    spin(0.5, nil);
    [self checkServedBytesOf:first size:packFiles()[0].size server:result->serverURL];

    // After the reopen, data still comes: the next file, never downloaded before.
    auto next = std::make_shared<StreamResult>();
    NSError *error = nil;
    BOOL const switched = [streamer switchToFileWithSelection:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) {
        return indexOfName(names, second);
    } readyToPlay:^(NSURL *serverURL, NSURL *fileURL) {
        next->serverURL = serverURL;
        next->ready = YES;
    } failure:^(NSError *e) { next->error = e; } error:&error];
    XCTAssertTrue(switched, @"%@", error);
    [self waitFor:streamer result:next seconds:20];
    XCTAssertTrue(next->ready, @"%@", next->error);
    [self checkServedBytesOf:second size:packFiles()[2].size server:next->serverURL];
    [self cancel:streamer deleteData:YES];
}

/// Starts `name` under a rate limit with `profile`; returns whether the file's last piece was on
/// disk when the stream became ready (the tail waited for, or not).
- (BOOL)lastPieceWasThereAtReadyFor:(NSString *)name profile:(PTStreamProfile)profile {
    auto result = std::make_shared<StreamResult>();
    PTTorrentStreamer *streamer = [[PTTorrentStreamer alloc] init];
    streamer.downloadDirectoryOverride = [[self streamDirectory] stringByAppendingPathComponent:
                                          [NSString stringWithFormat:@"%@-%ld", name.pathExtension, (long)profile]];
    streamer.streamProfile = profile;
    // Slow enough that the whole file is far from there when the head is.
    streamer.downloadRateLimit = int(256 * kKiB);
    __block BOOL lastPieceThere = NO;
    __weak PTTorrentStreamer *weakStreamer = streamer;
    [streamer startStreamingFromMultiTorrentFileOrMagnetLink:gPrivateTorrent progress:^(PTTorrentStatus s) {}
        readyToPlay:^(NSURL *u, NSURL *f) {
            lt::torrent_handle handle = weakStreamer.torrentHandle;
            auto ti = handle.torrent_file();
            int const index = indexOfName(weakStreamer.torrentFileNames, name);
            lt::file_index_t const file(index);
            lt::piece_index_t const last = ti->map_file(file, ti->files().file_size(file) - 1, 0).piece;
            lastPieceThere = handle.have_piece(last);
            result->serverURL = u;
            result->ready = YES;
        }
        failure:^(NSError *e) { result->error = e; }
        selectFileToStream:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) { return indexOfName(names, name); }];
    [self waitFor:streamer result:result seconds:30];
    BOOL const complete = streamer.isFileComplete;
    // Cancelled before any assertion: a stream left running would break the next tests.
    [self cancel:streamer deleteData:YES];
    XCTAssertTrue(result->ready, @"%@ ready: %@", name, result->error);
    XCTAssertFalse(complete, @"%@: the file is not all there at ready (rate limit)", name);
    return lastPieceThere;
}

/// The audio profile waits for the end of a track only where the format may need it at open.
- (void)testAudioProfileWaitsForTheTailOnlyWhereTheFormatNeedsIt {
    NSString *flac = packFiles()[3].name;
    NSString *m4a = packFiles()[4].name;
    XCTAssertFalse([self lastPieceWasThereAtReadyFor:flac profile:PTStreamProfileAudio],
                   @"FLAC: ready from the start of the file, its end not waited for");
    XCTAssertTrue([self lastPieceWasThereAtReadyFor:m4a profile:PTStreamProfileAudio],
                  @"M4A: the moov may be at the end, waited for");
    XCTAssertTrue([self lastPieceWasThereAtReadyFor:flac profile:PTStreamProfileVideo],
                  @"the video profile always waits for the tail");
}

/// With uploads not allowed (cellular), a peer that connects gets nothing from the session
/// while the stream downloads; allowed again, a peer gets data.
- (void)testUploadsNotAllowedSendNothingAndTheStreamGoesOn {
    NSString *name = packFiles()[3].name;
    auto result = std::make_shared<StreamResult>();
    PTTorrentStreamer *streamer = [[PTTorrentStreamer alloc] init];
    streamer.downloadDirectoryOverride = [[self streamDirectory] stringByAppendingPathComponent:@"uploads"];
    streamer.streamProfile = PTStreamProfileAudio;
    // Slow: the torrent is still downloading (not paused as finished) during the whole test.
    streamer.downloadRateLimit = int(384 * kKiB);
    [streamer startStreamingFromMultiTorrentFileOrMagnetLink:gPrivateTorrent progress:^(PTTorrentStatus s) {}
        readyToPlay:^(NSURL *u, NSURL *f) { result->serverURL = u; result->ready = YES; }
        failure:^(NSError *e) { result->error = e; }
        selectFileToStream:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) { return indexOfName(names, name); }];
    [self waitFor:streamer result:result seconds:30];

    PTTorrentsSession *session = [PTTorrentsSession sharedSession];
    int const port = session.listenPort;
    session.uploadsAllowed = NO;
    PTOfflineLeecher *refused = [[PTOfflineLeecher alloc] init];
    [refused leechTorrent:gPrivateTorrent savePath:[gWork stringByAppendingPathComponent:@"leecher-refused"] fromPort:port];
    int64_t const before = lt::torrent_handle(streamer.torrentHandle).status().total_wanted_done;
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:6]];
    int64_t const refusedBytes = [refused downloadedBytes];
    int64_t const after = lt::torrent_handle(streamer.torrentHandle).status().total_wanted_done;

    session.uploadsAllowed = YES;
    PTOfflineLeecher *served = [[PTOfflineLeecher alloc] init];
    [served leechTorrent:gPrivateTorrent savePath:[gWork stringByAppendingPathComponent:@"leecher-served"] fromPort:port];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
    while ([served downloadedBytes] == 0 && deadline.timeIntervalSinceNow > 0) {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
    }
    int64_t const servedBytes = [served downloadedBytes];
    BOOL const complete = streamer.isFileComplete;
    [self cancel:streamer deleteData:YES];
    refused = nil;
    served = nil;

    XCTAssertTrue(result->ready, @"ready: %@", result->error);
    XCTAssertEqual(refusedBytes, 0, @"no data sent while uploads are not allowed");
    XCTAssertGreaterThan(after, before, @"the stream downloads meanwhile");
    XCTAssertFalse(complete, @"still downloading when the second peer came (rate limit)");
    XCTAssertGreaterThan(servedBytes, 0, @"data sent once uploads are allowed again");

    session.uploadRateLimit = int(32 * kKiB);
    XCTAssertEqualObjects(session.networkSettingsForTesting[@"upload_rate_limit"], @(32 * kKiB));
    session.uploadRateLimit = 0;
    XCTAssertEqualObjects(session.networkSettingsForTesting[@"upload_rate_limit"], @0);
}

/// A prefetched file, once complete, is on disk where a player can read it directly; not
/// before.
- (void)testACompleteFileHasALocalURL {
    NSString *name = packFiles()[0].name;
    NSString *next = packFiles()[2].name;
    auto result = std::make_shared<StreamResult>();
    PTTorrentStreamer *streamer = [[PTTorrentStreamer alloc] init];
    streamer.downloadDirectoryOverride = [[self streamDirectory] stringByAppendingPathComponent:@"local"];
    [streamer startStreamingFromMultiTorrentFileOrMagnetLink:gPrivateTorrent progress:^(PTTorrentStatus s) {}
        readyToPlay:^(NSURL *u, NSURL *f) { result->serverURL = u; result->ready = YES; }
        failure:^(NSError *e) { result->error = e; }
        selectFileToStream:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) { return indexOfName(names, name); }];
    [self waitFor:streamer result:result seconds:30];
    int const nextIndex = indexOfName(streamer.torrentFileNames, next);
    NSURL *before = [streamer localURLOfCompleteFileAtIndex:nextIndex];
    [streamer prefetchFileAtIndex:nextIndex];
    __block NSURL *local = nil;
    spin(30, ^BOOL { local = [streamer localURLOfCompleteFileAtIndex:nextIndex]; return local != nil; });
    NSData *onDisk = local ? [NSData dataWithContentsOfURL:local] : nil;
    NSURL *outOfRange = [streamer localURLOfCompleteFileAtIndex:999];
    [self cancel:streamer deleteData:YES];

    XCTAssertTrue(result->ready, @"ready: %@", result->error);
    XCTAssertNil(before, @"not prefetched yet: no local URL");
    XCTAssertTrue(local.isFileURL, @"complete: %@", local);
    XCTAssertEqualObjects(onDisk, [NSData dataWithContentsOfFile:[gPackDir stringByAppendingPathComponent:next]], @"its exact bytes");
    XCTAssertNil(outOfRange);
}

/// Which pieces of a file a torrent has, in file order.
static std::vector<bool> piecesOf(PTTorrentStreamer *streamer, NSString *name) {
    lt::torrent_handle handle = streamer.torrentHandle;
    auto ti = handle.torrent_file();
    lt::file_index_t const file(indexOfName(streamer.torrentFileNames, name));
    lt::piece_index_t const last = ti->map_file(file, ti->files().file_size(file) - 1, 0).piece;
    std::vector<bool> pieces;
    for (auto piece = ti->map_file(file, 0, 0).piece; piece <= last; ++piece) pieces.push_back(handle.have_piece(piece));
    return pieces;
}

/// "1110…": for a failure's message.
static NSString *describe(std::vector<bool> const& pieces) {
    NSMutableString *text = [NSMutableString string];
    for (bool piece : pieces) [text appendString:piece ? @"1" : @"0"];
    return text;
}

/// Streams `name` until it is complete, then prefetches `next` under a rate limit until 2 MiB
/// of it are there.
- (PTTorrentStreamer *)stream:(NSString *)name thenPrefetch:(NSString *)next profile:(PTStreamProfile)profile {
    auto result = std::make_shared<StreamResult>();
    PTTorrentStreamer *streamer = [[PTTorrentStreamer alloc] init];
    streamer.downloadDirectoryOverride = [[self streamDirectory] stringByAppendingPathComponent:
                                          [NSString stringWithFormat:@"%@-%ld", next.pathExtension, (long)profile]];
    streamer.streamProfile = profile;
    [streamer startStreamingFromMultiTorrentFileOrMagnetLink:gPrivateTorrent progress:^(PTTorrentStatus s) {}
        readyToPlay:^(NSURL *u, NSURL *f) { result->serverURL = u; result->ready = YES; }
        failure:^(NSError *e) { result->error = e; }
        selectFileToStream:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) { return indexOfName(names, name); }];
    [self waitFor:streamer result:result seconds:30];
    spin(30, ^BOOL { return streamer.isFileComplete; });
    streamer.downloadRateLimit = int(1 * kMiB);
    [streamer prefetchFileAtIndex:indexOfName(streamer.torrentFileNames, next)];
    spin(30, ^BOOL {
        std::vector<bool> const pieces = piecesOf(streamer, next);
        return std::count(pieces.begin(), pieces.end(), true) >= 32;
    });
    return streamer;
}

/// A prefetched video has its tail (what readiness waits for, what a player reads at open)
/// long before the rest: the switch to it is ready from the disk, at any download rate.
- (void)testAPrefetchedVideoHasWhatTheSwitchWaitsFor {
    NSString *next = packFiles()[3].name; // 12 MiB, 64 KiB pieces: head 5, tail 10
    PTTorrentStreamer *streamer = [self stream:packFiles()[2].name thenPrefetch:next profile:PTStreamProfileVideo];
    std::vector<bool> const pieces = piecesOf(streamer, next);
    // From here on nothing useful comes in any more.
    streamer.downloadRateLimit = 1024;
    auto result = std::make_shared<StreamResult>();
    NSError *error = nil;
    NSDate *start = [NSDate date];
    BOOL const switched = [streamer switchToFileWithSelection:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) {
        return indexOfName(names, next);
    } readyToPlay:^(NSURL *u, NSURL *f) { result->serverURL = u; result->ready = YES; }
      failure:^(NSError *e) { result->error = e; } error:&error];
    [self waitFor:streamer result:result seconds:10];
    NSTimeInterval const took = -start.timeIntervalSinceNow;
    [self cancel:streamer deleteData:YES];

    XCTAssertGreaterThan(pieces.size(), 190u);
    long const there = std::count(pieces.begin(), pieces.end(), true);
    XCTAssertGreaterThanOrEqual(there, 32);
    XCTAssertLessThan(there, 100, @"far from complete");
    XCTAssertTrue(std::all_of(pieces.begin(), pieces.begin() + 5, [](bool p) { return p; }), @"its head");
    XCTAssertTrue(std::all_of(pieces.end() - 10, pieces.end(), [](bool p) { return p; }), @"its tail");
    XCTAssertTrue(switched, @"%@", error);
    XCTAssertTrue(result->ready, @"ready without another piece: %@", result->error);
    XCTAssertLessThan(took, 3);
}

/// The audio profile prefetches what its own start needs: a FLAC has no tail and stays in file
/// order, an M4A may have its moov at the end.
- (void)testAPrefetchedTrackFollowsTheAudioProfile {
    NSString *flac = packFiles()[3].name;
    NSString *m4a = packFiles()[4].name;
    PTTorrentStreamer *streamer = [self stream:packFiles()[2].name thenPrefetch:flac profile:PTStreamProfileAudio];
    std::vector<bool> const flacPieces = piecesOf(streamer, flac);
    [self cancel:streamer deleteData:YES];
    streamer = [self stream:packFiles()[2].name thenPrefetch:m4a profile:PTStreamProfileAudio];
    std::vector<bool> const m4aPieces = piecesOf(streamer, m4a);
    [self cancel:streamer deleteData:YES];

    XCTAssertTrue(std::all_of(flacPieces.begin(), flacPieces.begin() + 8, [](bool p) { return p; }), @"FLAC: its start");
    // (Its very last piece is also its neighbour's in the torrent, maybe the streamed file's.)
    XCTAssertFalse(std::any_of(flacPieces.end() - 10, flacPieces.end() - 1, [](bool p) { return p; }), @"FLAC: not its end: %@", describe(flacPieces));
    XCTAssertTrue(std::all_of(m4aPieces.begin(), m4aPieces.begin() + 8, [](bool p) { return p; }), @"M4A: its start");
    XCTAssertTrue(m4aPieces.back(), @"M4A: its last piece");
    XCTAssertFalse(m4aPieces[m4aPieces.size() - 3], @"M4A: only that one");
}

/// Prefetched while the streamed file still downloads: its first pieces wait for everything
/// the stream wants soon, then pass before the rest of the streamed file.
- (void)testAPrefetchWaitsForTheStreamsWindow {
    NSString *name = packFiles()[3].name;
    NSString *next = packFiles()[4].name;
    auto result = std::make_shared<StreamResult>();
    PTTorrentStreamer *streamer = [[PTTorrentStreamer alloc] init];
    streamer.downloadDirectoryOverride = [[self streamDirectory] stringByAppendingPathComponent:@"window"];
    streamer.downloadRateLimit = int(512 * kKiB);
    [streamer startStreamingFromMultiTorrentFileOrMagnetLink:gPrivateTorrent progress:^(PTTorrentStatus s) {}
        readyToPlay:^(NSURL *u, NSURL *f) { result->serverURL = u; result->ready = YES; }
        failure:^(NSError *e) { result->error = e; }
        selectFileToStream:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) { return indexOfName(names, name); }];
    [self waitFor:streamer result:result seconds:30];
    // A seek to the middle: the window there is all missing when the prefetch starts.
    int64_t const seek = 6 * kMiB;
    streamer.readPosition = seek;
    [streamer prefetchFileAtIndex:indexOfName(streamer.torrentFileNames, next)];
    __block std::vector<bool> streamed, prefetched;
    __block BOOL windowFirst = NO, seen = NO;
    spin(30, ^BOOL {
        prefetched = piecesOf(streamer, next);
        streamed = piecesOf(streamer, name);
        if (!seen && prefetched[prefetched.size() - 2]) {
            seen = YES;
            auto const window = streamed.begin() + seek / (64 * kKiB) + 1;
            windowFirst = std::all_of(window, window + 4, [](bool p) { return p; })
                && std::all_of(streamed.end() - 10, streamed.end(), [](bool p) { return p; });
        }
        return std::all_of(prefetched.end() - 10, prefetched.end(), [](bool p) { return p; });
    });
    long const streamedCount = std::count(streamed.begin(), streamed.end(), true);
    [self cancel:streamer deleteData:YES];

    XCTAssertTrue(seen, @"the prefetched file's tail came: %@, streamed %@", describe(prefetched), describe(streamed));
    XCTAssertTrue(windowFirst, @"after the streamed file's window and tail: %@", describe(streamed));
    XCTAssertLessThan(streamedCount, 100, @"before the rest of the streamed file");
}

/// The finish of the streamed file may be handled after a prefetch asked for another file (a
/// busy device): it must not pause the torrent the prefetch needs.
- (void)testAFinishHandledAfterThePrefetchDoesNotStopIt {
    NSString *next = packFiles()[3].name;
    auto result = std::make_shared<StreamResult>();
    PTTorrentStreamer *streamer = [[PTTorrentStreamer alloc] init];
    streamer.downloadDirectoryOverride = [[self streamDirectory] stringByAppendingPathComponent:@"late"];
    [streamer startStreamingFromMultiTorrentFileOrMagnetLink:gPrivateTorrent progress:^(PTTorrentStatus s) {}
        readyToPlay:^(NSURL *u, NSURL *f) { result->serverURL = u; result->ready = YES; }
        failure:^(NSError *e) { result->error = e; }
        selectFileToStream:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) { return indexOfName(names, packFiles()[2].name); }];
    [self waitFor:streamer result:result seconds:30];
    spin(30, ^BOOL { return streamer.isFileComplete; });
    streamer.downloadRateLimit = int(1 * kMiB);
    [streamer prefetchFileAtIndex:indexOfName(streamer.torrentFileNames, next)];
    [streamer torrentFinishedAlert:streamer.torrentHandle];
    __block long there = 0;
    spin(15, ^BOOL {
        std::vector<bool> const pieces = piecesOf(streamer, next);
        there = std::count(pieces.begin(), pieces.end(), true);
        return there >= 32;
    });
    [self cancel:streamer deleteData:YES];
    XCTAssertGreaterThanOrEqual(there, 32);
}

/// A torrent whose streamed file is complete is paused (finishTorrent:, no seeding): a file
/// prefetched then still downloads.
- (void)testPrefetchOnAFinishedTorrentDownloads {
    NSString *name = packFiles()[0].name;
    NSString *next = packFiles()[2].name;
    auto result = std::make_shared<StreamResult>();
    PTTorrentStreamer *streamer = [[PTTorrentStreamer alloc] init];
    streamer.downloadDirectoryOverride = [[self streamDirectory] stringByAppendingPathComponent:@"finished"];
    [streamer startStreamingFromMultiTorrentFileOrMagnetLink:gPrivateTorrent progress:^(PTTorrentStatus s) {}
        readyToPlay:^(NSURL *u, NSURL *f) { result->serverURL = u; result->ready = YES; }
        failure:^(NSError *e) { result->error = e; }
        selectFileToStream:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) { return indexOfName(names, name); }];
    [self waitFor:streamer result:result seconds:30];
    spin(30, ^BOOL { return streamer.isFileComplete; });
    // Let the progress monitor see the torrent finished and pause it.
    spin(5, ^BOOL { return lt::torrent_handle(streamer.torrentHandle).status().flags & lt::torrent_flags::paused ? YES : NO; });
    BOOL const paused = (lt::torrent_handle(streamer.torrentHandle).status().flags & lt::torrent_flags::paused) ? YES : NO;
    int const nextIndex = indexOfName(streamer.torrentFileNames, next);
    [streamer prefetchFileAtIndex:nextIndex];
    // No connect_peer: the seed the finish dropped must be connected again by the engine.
    __block NSURL *local = nil;
    spin(30, ^BOOL { local = [streamer localURLOfCompleteFileAtIndex:nextIndex]; return local != nil; });
    [self cancel:streamer deleteData:YES];

    XCTAssertTrue(result->ready, @"ready: %@", result->error);
    XCTAssertTrue(paused, @"the finished torrent was paused");
    XCTAssertTrue(local.isFileURL, @"the prefetched file completed");
}

/// A small file of the torrent (a CUE sheet) is fetched next to the stream, at once, with
/// its exact bytes.
- (void)testASmallFileIsFetchedNextToTheStream {
    NSString *name = packFiles()[3].name;
    NSString *cue = packFiles()[5].name;
    auto result = std::make_shared<StreamResult>();
    PTTorrentStreamer *streamer = [[PTTorrentStreamer alloc] init];
    streamer.downloadDirectoryOverride = [[self streamDirectory] stringByAppendingPathComponent:@"fetch"];
    streamer.streamProfile = PTStreamProfileAudio;
    streamer.downloadRateLimit = int(256 * kKiB);
    [streamer startStreamingFromMultiTorrentFileOrMagnetLink:gPrivateTorrent progress:^(PTTorrentStatus s) {}
        readyToPlay:^(NSURL *u, NSURL *f) { result->serverURL = u; result->ready = YES; }
        failure:^(NSError *e) { result->error = e; }
        selectFileToStream:^int(NSArray<NSString *> *names, NSArray<NSNumber *> *sizes) { return indexOfName(names, name); }];
    [self waitFor:streamer result:result seconds:30];

    __block NSData *fetched = nil;
    __block BOOL called = NO;
    NSDate *start = [NSDate date];
    [streamer fetchFileAtIndex:indexOfName(streamer.torrentFileNames, cue) timeout:15 completion:^(NSData *data) {
        fetched = data;
        called = YES;
    }];
    spin(20, ^BOOL { return called; });
    NSTimeInterval const took = -start.timeIntervalSinceNow;
    __block BOOL outOfRange = NO;
    [streamer fetchFileAtIndex:999 timeout:1 completion:^(NSData *data) { outOfRange = data == nil; }];
    spin(3, ^BOOL { return outOfRange; });
    BOOL const complete = streamer.isFileComplete;
    [self cancel:streamer deleteData:YES];

    XCTAssertTrue(result->ready, @"ready: %@", result->error);
    NSData *expected = [NSData dataWithContentsOfFile:[gPackDir stringByAppendingPathComponent:cue]];
    XCTAssertEqualObjects(fetched, expected, @"the CUE sheet's exact bytes");
    XCTAssertLessThan(took, 5, @"at top priority, not behind the stream's window");
    XCTAssertFalse(complete, @"the stream still downloads (rate limit)");
    XCTAssertTrue(outOfRange, @"an index out of range: nil");
}

/// A pack without the episode wanted: the selection chooses no file, the stream fails at
/// once with PTTorrentStreamerErrorNoFileSelected and nothing is downloaded.
- (void)testChoosingNoFileFailsBeforeDownloading {
    auto result = std::make_shared<StreamResult>();
    int64_t const uploadedBefore = [gSeeder uploadedBytes];
    PTTorrentStreamer *streamer = [self stream:gPrivateTorrent directory:[self streamDirectory] result:result
                                        choose:^int(NSArray<NSString *> *names) { return PTTorrentStreamerNoFileIndex; }];
    [self waitFor:streamer result:result seconds:10];
    XCTAssertFalse(result->ready);
    XCTAssertEqualObjects(result->error.domain, PTTorrentStreamerErrorDomain);
    XCTAssertEqual(result->error.code, PTTorrentStreamerErrorNoFileSelected, @"%@", result->error);
    XCTAssertGreaterThan(result->error.localizedDescription.length, 0u);
    spin(1, nil);
    XCTAssertEqual([gSeeder uploadedBytes] - uploadedBefore, 0, @"nothing downloaded");
    [self cancel:streamer deleteData:YES];

    // Any index out of range is "no file" too.
    auto outOfRange = std::make_shared<StreamResult>();
    PTTorrentStreamer *other = [self stream:gPrivateTorrent directory:[self streamDirectory] result:outOfRange
                                     choose:^int(NSArray<NSString *> *names) { return (int)names.count; }];
    [self waitFor:other result:outOfRange seconds:10];
    XCTAssertEqual(outOfRange->error.code, PTTorrentStreamerErrorNoFileSelected, @"%@", outOfRange->error);
    [self cancel:other deleteData:YES];
}

@end

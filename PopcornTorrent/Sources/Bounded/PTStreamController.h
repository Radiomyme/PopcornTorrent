//
//  PTStreamController.h
//  PopcornTorrent
//
//  Per-stream controller shared by `PTTorrentStreamer` (any thread), its HTTP
//  responses (GCD queues) and a libtorrent torrent plugin (network thread).
//  It owns the piece availability map, plans the download window, paces the
//  download and, in bounded mode, deletes the pieces the consumer is done with.
//

#pragma once

#import <Foundation/Foundation.h>

#include <atomic>
#include <chrono>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <shared_mutex>
#include <string>
#include <vector>

#include "PTBoundedLogic.hpp"

namespace libtorrent {
struct torrent;
struct torrent_plugin;
struct torrent_handle;
}

namespace ptbounded {

class PeerPlugin;

struct StreamConfig {
    FileGeometry geometry;
    BudgetPlan budget;
    bool bounded = false;
    int64_t reserveBytes = kDefaultReserveBytes;
    int windowPieces = 1;                // window ahead of the read piece (MIN_PIECES in full mode)
    int deadlineHorizonPieces = 0;       // full mode: time-critical part of the window (0 = all of it,
                                         // negative: none, only late pieces readers wait for)
    int topPriorityPieces = 0;           // full mode: the window pieces at priority 7 (0 = all)
    int lateAfterMs = 0;                 // full mode: a piece a reader waits for gets a deadline after
                                         // this long (0: at once)
    int tailPieces = kTailPinPieces;     // pinned pieces at the end of the file (full mode: 0, none)
    int urgentTailPieces = 0;            // full mode: only the last `urgentTailPieces` of them get
                                         // deadlines (the stream waits for those), 0 = all
    int deadlineFirstMs = 100;
    int deadlineStepMs = 0;
    bool useDeadlines = true;            // libtorrent piece deadlines (time-critical pieces)
    std::string filePath;                // absolute path of the selected file
    std::string directoryPath;           // existing directory on the same volume
    std::vector<int32_t> requiredPieces; // must be on disk before the stream is ready
    std::string pieceHashes;             // SHA-1 of each piece of the file (20 bytes per piece, from
                                         // firstPiece()); zeros for a piece not wholly inside the file
    bool fileExisted = false;            // the file held data before the stream started
    bool sharedTorrent = false;          // the torrent belongs to another streamer (a download this
                                         // stream joined): the pieces it already has are trusted
                                         // only after its write cache was flushed
};

enum ReadResult : int {
    ReadOK = 0,
    ReadFreed = 1,     // the range was deleted (bounded mode); it will never come back
    ReadCancelled = 2,
    ReadIOError = 3,
    ReadTimedOut = 4,
    ReadUnwanted = 5,  // the reader was superseded and the piece is no longer downloaded
};

struct StreamStatistics {
    bool bounded = false;
    int64_t fileSize = 0;
    int64_t pieceLength = 0;
    int64_t torrentBudget = 0;
    int64_t aheadBudget = 0;
    int64_t aheadBytes = 0;
    int64_t behindBytes = 0;
    int64_t pinnedBytes = 0;
    int64_t dataBytes = 0;
    int64_t freeBytes = 0;
    int64_t reserveBytes = 0;
    int64_t readPosition = 0;
    int64_t consumedBefore = 0;
    int64_t lowestAvailableOffset = 0;
    int64_t servedOffset = 0;
    int64_t headPinEnd = 0;
    int64_t tailPinStart = 0;
    int64_t everDownloaded = 0;
    int64_t freedPieces = 0;
    int64_t droppedPieces = 0;
    int64_t punchedBytes = 0;
    int64_t punchErrors = 0;
    int64_t diskFullEvents = 0;
    int64_t fileErrors = 0;
    int64_t dontHaveSent = 0;
    int64_t rescuedBlocks = 0;      // block requests of late pieces taken back from slow peers
    int64_t partialPunched = 0;
    int64_t reclaimedBytes = 0;     // allocation runaway: blocks punched out of regions with no data
    bool presized = false;          // the file was created at its final size (a hole) before any write
    int64_t stuckPiecesRestored = 0; // bounded: pieces libtorrent held as written but never verified,
                                     // handed back to its picker (restoreStuckPieces)
    double diskStarvedSeconds = 0;  // bounded: how long the volume has been too full to download (0 = not)
    int64_t waiters = 0;
    int downloadLimit = 0;
    int paceState = 0;
    double consumeRate = 0;
};

class StreamController : public std::enable_shared_from_this<StreamController> {
public:
    using ReadCallback = std::function<void(NSData *data, int result)>;

    StreamController();
    ~StreamController();
    StreamController(StreamController const&) = delete;
    StreamController& operator=(StreamController const&) = delete;

    // Any thread.
    void configure(StreamConfig const& config);
    bool isConfigured() const { return m_configured.load(); }
    bool isBounded() const { return m_bounded.load(); }
    int64_t fileSize() const { return m_configured ? m_config.geometry.fileSize : 0; }
    /// Where the selected file sits in the torrent's pieces (invalid before `configure`).
    FileGeometry geometry() const { return m_configured ? m_config.geometry : FileGeometry(); }
    void setReadPosition(int64_t offset);
    void setConsumedBefore(int64_t offset);
    void setTorrentBudget(int64_t bytes);
    /// Bytes other writers of the volume (offline downloads in progress) will still add:
    /// `freeBytes()` leaves them out.
    void setPendingExternalBytes(int64_t bytes);
    int64_t readPosition() const { return m_readPosition.load(); }
    int64_t consumedBefore() const { return m_consumedBefore.load(); }
    /// Bounded: below it (apart from the pinned head) data is deleted or about to be. Exact at
    /// call time: it follows `consumedBefore` at once. 0 in full mode.
    int64_t lowestAvailableOffset() const;
    int64_t servedOffset() const { return m_servedOffset.load(); }
    int64_t everDownloadedBytes() const { return m_everDownloaded.load(); }
    int64_t firstMissingOffset(int64_t from) const;
    bool isRangeOnDisk(int64_t offset, int64_t length) const;
    bool isOffsetFreed(int64_t offset) const;
    /// Bounded: the byte will never be readable again in this stream (freed, or consumed
    /// while it was not on disk). Reads there fail at once.
    bool isOffsetGone(int64_t offset) const;
    bool isFileComplete() const;
    /// Lowest offset from which every byte up to `offset` is on disk and stays there (see
    /// ptbounded::contiguousAvailableStart).
    int64_t contiguousAvailableStart(int64_t offset) const;
    /// Every piece of the file passed its hash check (on disk, or its write being confirmed).
    bool allPiecesHaveData() const;
    int64_t bytesOnDisk() const;
    /// Free space of the volume as this stream may use it: minus the pending external bytes.
    int64_t freeBytes() const;
    std::pair<int, int> requiredProgress() const;
    /// Bounded: seconds the volume has been too full for the download to go on
    /// (ptbounded::isDiskStarved, evaluated on every plan); 0 when it is not.
    double diskStarvedSeconds() const;
    float windowProgress() const;
    StreamStatistics statistics() const;
    /// HTTP readers. The primary reader (the one streaming) drives the read
    /// position; pieces any reader waits for are fetched first.
    int64_t openReader(int64_t start);
    void closeReader(int64_t reader);
    /// Reads up to `maxLength` bytes at `offset` once they are on disk.
    void readAsync(int64_t reader, int64_t offset, int64_t maxLength, ReadCallback callback);
    void noteFileError(bool diskFull);
    void setAvailabilityHandler(std::function<void()> handler);
    void cancel();
    void requestUpdate();
    /// Full mode: libtorrent turned the torrent finished with pieces of the file missing
    /// (PTTorrentStreamer torrentFinishedAlert:). Asks for a plan, and makes sure the torrent
    /// connects to its known peers again once that plan wants the missing pieces (see apply).
    void noteEarlyFinish();
    /// Full mode: pieces of another file of the torrent (a prefetched one, already wanted at low
    /// priority) to fetch before the rest of it. At top priority while nothing this stream needs
    /// soon is missing (its window, its tail, what a reader waits for), else back to low.
    void fetchFirst(std::vector<int32_t> const& pieces);
    /// Shared torrents (a stream joined a download's torrent): only the newest controller of
    /// a torrent drives its priorities and deadlines. `suspendPlanning` hands the torrent
    /// over (this controller's deadlines are reset; its state, verification and HTTP reads go
    /// on); `resumePlanning` takes it back.
    void suspendPlanning();
    void resumePlanning();
    /// A guest stops driving the torrent it joined: its deadlines are reset and its plugin is
    /// removed from the torrent, then `next` (if any) resumes driving it, in that order on the
    /// network thread. The torrent itself is left as it is.
    void detach(std::shared_ptr<StreamController> const& next);

    // libtorrent network thread only (called by the plugin).
    void attach(libtorrent::torrent& torrent, std::weak_ptr<libtorrent::torrent_plugin> const& plugin);
    void addPeer(std::shared_ptr<PeerPlugin> const& peer);
    void onPiecePassed(libtorrent::torrent& torrent, int32_t piece);
    void onPieceFailed(int32_t piece);
    void onTick(libtorrent::torrent& torrent);

private:
    std::atomic<uint8_t>& slot(int32_t piece) const;
    uint8_t stateOf(int32_t piece) const;
    bool inFile(int32_t piece) const;
    PinSet pins() const;
    void apply(libtorrent::torrent& torrent, bool fromTick);
    void applyPriorities(libtorrent::torrent& torrent, std::vector<uint8_t> const& priorities);
    void applyFetchFirst(libtorrent::torrent& torrent, PlanOutput const& plan, std::vector<uint8_t> const& states);
    void applyDeadlines(libtorrent::torrent& torrent, std::vector<std::pair<int32_t, int>> const& deadlines);
    void resetDeadlines(libtorrent::torrent& torrent);
    void releasePieces(libtorrent::torrent& torrent, std::vector<int32_t> const& pieces, uint8_t newState);
    void punchPartialPieces(libtorrent::torrent& torrent);
    /// How long a reader waits for a piece before it is late (see rescueLatePieces).
    std::chrono::milliseconds lateThreshold() const;
    /// Network thread, once a second: the requests for blocks of late pieces that slow or
    /// stalled peers would deliver after kRescueEtaMs are taken back, for faster peers.
    void rescueLatePieces(libtorrent::torrent& torrent);
    /// Allocation runaway backstop (network thread): the file holds far more blocks than
    /// its data while the disk is short; punches every missing piece libtorrent has no
    /// block of back to a hole. Returns the bytes punched.
    int64_t reclaimAllocatedHoles(libtorrent::torrent& torrent, int64_t allocated, int64_t dataBytes);
    /// Bounded: creates the file at its final size, as a hole, before libtorrent writes any of
    /// it, so that no write ever extends the file (network thread; see the .mm for why).
    void presizeFile();
    void restoreStuckPieces(libtorrent::torrent& torrent);
    std::vector<uint8_t> snapshotStates() const;
    bool isPinnedOffset(int64_t offset) const;
    void sweepWaiters(PlanOutput const& plan);
    void scheduleVerify(int32_t piece, int attempt, bool flushed);
    void verify(int32_t piece, int attempt, bool flushed);
    bool isSuspect(int32_t piece) const;
    bool hasPieceHash(int32_t piece) const;
    bool contentMatches(int32_t piece);
    void punch(int32_t piece, uint8_t newState);
    void markOnDisk(int32_t piece);
    void scheduleHeadParse();
    void parseHead();
    void performRead(int64_t reader, int64_t offset, int64_t maxLength, ReadCallback callback);
    void noteServed(int64_t reader, int64_t offset, int64_t end);
    void moveReadPosition(int64_t offset);
    void requestFlush(int32_t piece);
    void failWaiters(int32_t piece, int result);
    void notifyAvailability();
    int fileDescriptor();

    StreamConfig m_config;
    std::atomic<bool> m_configured{false};
    std::atomic<bool> m_bounded{false};
    std::atomic<bool> m_cancelled{false};
    std::atomic<bool> m_suspended{false};     // another controller drives the (shared) torrent
    std::atomic<bool> m_cacheFlushed{false};  // sharedTorrent: the torrent's write cache was flushed
    std::unique_ptr<std::atomic<uint8_t>[]> m_states;
    // Pieces whose region of the file may hold stale bytes (a failed hash check, a file
    // that existed before), or every piece on a volume without holes: verified by content.
    std::unique_ptr<std::atomic<bool>[]> m_suspect;
    bool m_holesSupported = true;
    int32_t m_count = 0;
    int32_t m_first = 0;

    std::atomic<int64_t> m_readPosition{0};
    std::atomic<int64_t> m_consumedBefore{0};
    std::atomic<int64_t> m_lowestAvailable{0};
    std::atomic<int64_t> m_servedOffset{0};
    std::atomic<int64_t> m_everDownloaded{0};
    std::atomic<int64_t> m_requestedBudget{0};
    std::atomic<int64_t> m_pendingExternal{0};
    std::atomic<int32_t> m_plannedReadPiece{-1};
    std::atomic<int32_t> m_plannedConsumedPiece{-1};

    // Head pins (bounded mode).
    std::atomic<int64_t> m_headPinEnd{kHeadPinLimit};
    std::atomic<int64_t> m_parsedTailStart{-1};
    std::atomic<bool> m_headParsed{false};
    std::atomic<bool> m_headParseScheduled{false};
    std::atomic<int32_t> m_parserNeedPiece{-1};

    // Statistics.
    std::atomic<int64_t> m_aheadBytes{0}, m_behindBytes{0}, m_pinnedBytes{0}, m_dataBytes{0};
    std::atomic<int64_t> m_aheadBudget{0}, m_lastFreeBytes{0};
    std::atomic<int64_t> m_freedPieces{0}, m_droppedPieces{0}, m_punchedBytes{0}, m_punchErrors{0};
    std::atomic<int64_t> m_diskFullEvents{0}, m_fileErrors{0}, m_dontHaveSent{0}, m_partialPunched{0};
    std::atomic<int64_t> m_reclaimedBytes{0}, m_stuckRestored{0};
    std::atomic<int64_t> m_rescuedBlocks{0};   // block requests taken back from slow peers
    std::atomic<int64_t> m_torrentRate{0};     // payload bytes/s of the torrent (network thread, each tick)
    std::chrono::steady_clock::time_point m_configuredAt; // set once by configure()
    std::atomic<bool> m_presized{false};
    std::atomic<int64_t> m_starvedSinceNanos{0}; // steady clock, 0 = not starved
    double m_lastReclaimTime = 0; // network thread
    int m_presizeFailures = 0;    // network thread
    std::atomic<int64_t> m_pendingPunches{0}, m_pendingPunchBytes{0}, m_allocatedBytes{0};
    std::atomic<int> m_downloadLimit{0}, m_paceState{0};
    std::atomic<int> m_windowTotal{0}, m_windowOnDisk{0};
    std::atomic<double> m_consumeRate{0};
    std::atomic<int> m_shrinkPercent{100};
    std::atomic<bool> m_diskFullPending{false};

    // Network thread.
    std::weak_ptr<libtorrent::torrent> m_torrent;
    std::weak_ptr<libtorrent::torrent_plugin> m_plugin;
    bool m_cacheFlushRequested = false;
    std::atomic<void *> m_io{nullptr};
    std::atomic<bool> m_updatePosted{false};
    std::atomic<bool> m_earlyFinish{false};   // noteEarlyFinish, until the torrent is not finished
    std::vector<uint8_t> m_appliedPriorities;
    std::map<int32_t, int> m_appliedDeadlines;
    bool m_initialSynced = false;
    int m_appliedLimit = -1;
    int64_t m_lastTickReadPosition = -1;
    std::vector<std::weak_ptr<PeerPlugin>> m_peers;
    std::vector<uint8_t> m_lastPlanPriorities;
    int32_t m_capSentinel = -1;
    std::set<int32_t> m_partialPunchedPieces;
    std::map<int32_t, int64_t> m_stuckSince; // restoreStuckPieces: piece -> steady nanos first seen stuck

    // HTTP readers waiting for a piece (guarded by m_mutex).
    struct Waiter {
        std::chrono::steady_clock::time_point since;
        int64_t reader;
        std::function<void(int)> resume;
    };
    struct Reader {
        int64_t end = 0;
        int64_t served = 0;
        std::chrono::steady_clock::time_point lastServed;
    };
    mutable std::mutex m_mutex;
    std::multimap<int32_t, Waiter> m_waiters;
    std::map<int64_t, Reader> m_readers;
    std::set<int32_t> m_fetchFirst;           // fetchFirst: those still missing (m_mutex)
    int64_t m_nextReader = 0;
    int64_t m_primaryReader = -1;
    std::function<void()> m_availabilityHandler;

    // File access: one O_RDWR descriptor shared by reads and hole punching.
    mutable std::shared_mutex m_fdLock;
    int m_fd = -1;
    dispatch_queue_t m_ioQueue;
    dispatch_queue_t m_readQueue;
};

/// Factory for `add_torrent_params::extensions`.
std::function<std::shared_ptr<libtorrent::torrent_plugin>(libtorrent::torrent_handle const&, void *)>
makeStreamPluginFactory(std::shared_ptr<StreamController> const& controller);

} // namespace ptbounded

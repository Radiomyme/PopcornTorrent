//
//  Header.h
//  
//
//  Created by Alexandru Tudose on 21.09.2022.
//
#import <Foundation/Foundation.h>

@interface PTTorrentsSession: NSObject

/// instantiate shared session used for torrents
/// call early in app life cycle for faster DHT boostrap
+ (instancetype)sharedSession;

/// The TCP port the session listens on (0 if it does not listen).
@property (nonatomic, readonly) int listenPort;

/// Upload rate limit of the whole session (every torrent, streams and downloads), in bytes
/// per second; 0 (default) for none. It counts protocol messages too: the requests a stream
/// sends go through it, so keep it at 16 KiB/s or more (a 16 KiB block takes a 17-byte
/// request). To send no data at all, use `uploadsAllowed`.
@property (atomic) int uploadRateLimit;

/// NO: no peer gets data from the session (no upload slot: libtorrent unchokes nobody, not
/// even peers on the local network, otherwise exempt);
/// downloads go on, requests still go out. For cellular networks. Peers unchoked before take
/// up to 15 s to be choked (libtorrent's unchoke interval). YES (default): 8 upload slots,
/// libtorrent's default.
@property (atomic) BOOL uploadsAllowed;

/// NO: no UPnP, NAT-PMP or local service discovery (LSD), whatever the platform: no port is
/// opened on the user's router and the torrents are not announced to the local network; only
/// peers the session reaches itself (outgoing connections, enough for a stream). YES
/// (default): each platform's defaults (on for tvOS and macOS, off on iOS).
@property (atomic) BOOL localNetworkDiscoveryAllowed;

/// YES: on iOS and tvOS, the network is reopened (sockets, DHT, re-announce) when the app
/// comes back from a suspension of more than 60 s, noticed by a 5 s main-queue tick even when
/// it is woken in the background (a play from the lock screen, with no "did become active").
/// For audio apps paused in the background. NO (default): only the existing tvOS wake path.
@property (atomic) BOOL reopensNetworkAfterSuspension;

@end


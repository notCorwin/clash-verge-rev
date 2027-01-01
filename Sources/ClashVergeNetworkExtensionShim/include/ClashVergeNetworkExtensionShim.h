#import <Foundation/Foundation.h>
#import <sys/types.h>

@class NEAppProxyUDPFlow;

NS_ASSUME_NONNULL_BEGIN

/// Returns the pid encoded in a Network Extension flow's `sourceAppAuditToken`.
/// Returns -1 when the token is missing or malformed.
pid_t CLSourcePIDFromAuditToken(NSData * _Nullable token);

/// Reads the hostname and port from a legacy NetworkExtension `NWHostEndpoint` wrapper.
/// Returns nil when `endpoint` is not a host endpoint.
NSDictionary<NSString *, NSString *> * _Nullable CLParseLegacyHostEndpoint(id _Nullable endpoint);

/// Writes datagrams with explicit source endpoints on macOS versions that predate the
/// Network framework endpoint API. Each endpoint dictionary has `hostname` and `port` keys.
void CLWriteLegacyDatagrams(
    NEAppProxyUDPFlow *flow,
    NSArray<NSData *> *datagrams,
    NSArray<NSDictionary<NSString *, NSString *> *> *endpoints,
    void (^completion)(NSError * _Nullable error)
);

NS_ASSUME_NONNULL_END

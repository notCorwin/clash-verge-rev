#import "ClashVergeNetworkExtensionShim.h"

#import <NetworkExtension/NetworkExtension.h>
#import <bsm/libbsm.h>
#import <string.h>

pid_t CLSourcePIDFromAuditToken(NSData * _Nullable token) {
    if (token == nil || token.length != sizeof(audit_token_t)) {
        return -1;
    }
    audit_token_t auditToken;
    [token getBytes:&auditToken length:sizeof(auditToken)];
    return audit_token_to_pid(auditToken);
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

NSDictionary<NSString *, NSString *> * _Nullable CLParseLegacyHostEndpoint(id _Nullable endpoint) {
    if (![endpoint isKindOfClass:[NWHostEndpoint class]]) {
        return nil;
    }
    NWHostEndpoint *hostEndpoint = (NWHostEndpoint *)endpoint;
    return @{
        @"hostname": hostEndpoint.hostname ?: @"",
        @"port": hostEndpoint.port ?: @"",
    };
}

void CLWriteLegacyDatagrams(
    NEAppProxyUDPFlow *flow,
    NSArray<NSData *> *datagrams,
    NSArray<NSDictionary<NSString *, NSString *> *> *endpoints,
    void (^completion)(NSError * _Nullable error)
) {
    NSMutableArray<NWEndpoint *> *legacyEndpoints = [NSMutableArray arrayWithCapacity:endpoints.count];
    for (NSDictionary<NSString *, NSString *> *endpoint in endpoints) {
        NSString *host = endpoint[@"hostname"] ?: @"";
        NSString *port = endpoint[@"port"] ?: @"";
        [legacyEndpoints addObject:[NWHostEndpoint endpointWithHostname:host port:port]];
    }
    [flow writeDatagrams:datagrams sentByEndpoints:legacyEndpoints completionHandler:^(NSError * _Nullable error) {
        completion(error);
    }];
}

#pragma clang diagnostic pop

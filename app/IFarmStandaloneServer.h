#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface IFarmStandaloneServer : NSObject

@property (nonatomic, readonly) BOOL running;
@property (nonatomic, readonly) uint16_t httpPort;
@property (nonatomic, readonly) uint16_t mjpegPort;
@property (nonatomic, readonly) uint64_t totalHttpRequests;

+ (instancetype)sharedServer;

- (BOOL)startWithHttpPort:(uint16_t)httpPort mjpegPort:(uint16_t)mjpegPort;
- (void)stop;

@end

NS_ASSUME_NONNULL_END

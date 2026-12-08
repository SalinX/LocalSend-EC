#import <Foundation/Foundation.h>
#import <Security/Security.h>

@interface LSIdentityManager : NSObject

@property (nonatomic, copy, readonly) NSString *fingerprint;
@property (nonatomic, copy, readonly) NSData *certificateData;
@property (nonatomic, copy, readonly) NSString *privateKeyPEM;
@property (nonatomic, assign, readonly) SecIdentityRef identity;
@property (nonatomic, assign, readonly) SecCertificateRef certificate;

+ (instancetype)sharedManager;
- (BOOL)loadOrCreateIdentity:(NSError **)error;
- (BOOL)resetIdentity:(NSError **)error;
- (BOOL)exportPrivateKey:(NSURL *)url error:(NSError **)error;

@end

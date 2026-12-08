#import "LSIdentityManager.h"
#import <CommonCrypto/CommonDigest.h>
#import <limits.h>

static NSString * const LSIdentityErrorDomain = @"org.localsend.identity";
static NSString * const LSIdentityCommonName = @"LocalSend User";

@interface LSIdentityManager () {
    SecIdentityRef _identity;
    SecCertificateRef _certificate;
    SecKeychainRef _keychain;
}
@property (nonatomic, copy, readwrite) NSString *fingerprint;
@property (nonatomic, copy, readwrite) NSData *certificateData;
@property (nonatomic, copy, readwrite) NSString *privateKeyPEM;
@property (nonatomic, strong) NSURL *temporaryDirectory;
@end

@implementation LSIdentityManager

+ (instancetype)sharedManager {
    static LSIdentityManager *manager;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [[LSIdentityManager alloc] init];
    });
    return manager;
}

- (SecIdentityRef)identity {
    return _identity;
}

- (SecCertificateRef)certificate {
    return _certificate;
}

- (BOOL)loadOrCreateIdentity:(NSError **)error {
    @synchronized (self) {
        if (_identity != NULL) {
            return YES;
        }

        NSURL *supportDirectory = [self applicationSupportDirectory:error];
        if (supportDirectory == nil || ![self createTemporaryKeychain:error]) {
            return NO;
        }

        NSURL *privateKeyURL = [supportDirectory URLByAppendingPathComponent:@"identity-private.pem"];
        NSURL *certificateURL = [supportDirectory URLByAppendingPathComponent:@"identity-certificate.pem"];
        NSURL *certificateDERURL = [supportDirectory URLByAppendingPathComponent:@"identity.der"];
        NSData *privateKeyData = [NSData dataWithContentsOfURL:privateKeyURL];
        NSData *certificatePEMData = [NSData dataWithContentsOfURL:certificateURL];
        NSData *certificateDERData = [NSData dataWithContentsOfURL:certificateDERURL];

        if (privateKeyData.length > 0 && certificatePEMData.length > 0 && [self certificateDataIsCompatible:certificateDERData]) {
            self.privateKeyPEM = [[NSString alloc] initWithData:privateKeyData encoding:NSUTF8StringEncoding];
            return [self importIdentityFromPrivateKeyURL:privateKeyURL certificateURL:certificateURL certificateDERData:certificateDERData error:error];
        }
        return [self generateAndStoreIdentityInDirectory:supportDirectory privateKeyURL:privateKeyURL certificateURL:certificateURL certificateDERURL:certificateDERURL error:error];
    }
}

- (BOOL)resetIdentity:(NSError **)error {
    @synchronized (self) {
        NSURL *supportDirectory = [self applicationSupportDirectory:error];
        if (!supportDirectory) return NO;
        for (NSString *name in @[@"identity-private.pem", @"identity-certificate.pem", @"identity.der"]) {
            NSURL *file = [supportDirectory URLByAppendingPathComponent:name];
            if ([[NSFileManager defaultManager] fileExistsAtPath:file.path] &&
                ![[NSFileManager defaultManager] removeItemAtURL:file error:error]) return NO;
        }
        if (_identity) { CFRelease(_identity); _identity = NULL; }
        if (_certificate) { CFRelease(_certificate); _certificate = NULL; }
        if (_keychain) { CFRelease(_keychain); _keychain = NULL; }
        if (self.temporaryDirectory) {
            [[NSFileManager defaultManager] removeItemAtURL:self.temporaryDirectory error:nil];
            self.temporaryDirectory = nil;
        }
        self.fingerprint = @"";
        self.certificateData = nil;
        return [self loadOrCreateIdentity:error];
    }
}

- (BOOL)exportPrivateKey:(NSURL *)url error:(NSError **)error {
    NSURL *directory = [self applicationSupportDirectory:error];
    if (!directory) return NO;
    NSURL *source = [directory URLByAppendingPathComponent:@"identity-private.pem"];
    NSData *keyData = [NSData dataWithContentsOfURL:source];
    if (!keyData.length) {
        if (error) *error = [self errorWithCode:20 message:@"The LocalSend identity private key could not be read."];
        return NO;
    }
    return [keyData writeToURL:url options:NSDataWritingAtomic error:error];
}

- (NSURL *)applicationSupportDirectory:(NSError **)error {
    NSArray<NSURL *> *directories = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask];
    NSURL *baseDirectory = directories.firstObject;
    if (baseDirectory == nil) {
        if (error) {
            *error = [self errorWithCode:1 message:@"The application support folder is unavailable."];
        }
        return nil;
    }

    NSURL *directory = [baseDirectory URLByAppendingPathComponent:@"LocalSend" isDirectory:YES];
    NSDictionary *attributes = @{NSFilePosixPermissions: @0700};
    if (![[NSFileManager defaultManager] createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:attributes error:error]) {
        return nil;
    }
    return directory;
}

- (BOOL)createTemporaryKeychain:(NSError **)error {
    NSString *directoryName = [NSString stringWithFormat:@"localsend-identity-%@", [NSUUID UUID].UUIDString];
    NSURL *directory = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:directoryName] isDirectory:YES];
    if (![[NSFileManager defaultManager] createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:error]) {
        return NO;
    }
    self.temporaryDirectory = directory;

    NSURL *keychainURL = [directory URLByAppendingPathComponent:@"identity.keychain"];
    NSData *passwordData = [[[NSUUID UUID].UUIDString dataUsingEncoding:NSUTF8StringEncoding] copy];
    OSStatus status = SecKeychainCreate(keychainURL.fileSystemRepresentation,
                                        (UInt32)passwordData.length,
                                        passwordData.bytes,
                                        false,
                                        NULL,
                                        &_keychain);
    if (status == errSecSuccess) {
        status = SecKeychainUnlock(_keychain, (UInt32)passwordData.length, passwordData.bytes, true);
    }
    if (status == errSecSuccess) {
        SecKeychainSettings settings = {0};
        settings.version = SEC_KEYCHAIN_SETTINGS_VERS1;
        status = SecKeychainCopySettings(_keychain, &settings);
        if (status == errSecSuccess) {
            settings.lockOnSleep = false;
            settings.useLockInterval = false;
            settings.lockInterval = INT_MAX;
            status = SecKeychainSetSettings(_keychain, &settings);
        }
    }
    if (status != errSecSuccess) {
        if (error) {
            *error = [self errorWithCode:(NSInteger)status message:@"A temporary certificate keychain could not be created or kept unlocked for this app session."];
        }
        return NO;
    }
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:keychainURL.path error:nil];
    return YES;
}

- (BOOL)generateAndStoreIdentityInDirectory:(NSURL *)supportDirectory
                              privateKeyURL:(NSURL *)privateKeyURL
                              certificateURL:(NSURL *)certificateURL
                         certificateDERURL:(NSURL *)certificateDERURL
                                      error:(NSError **)error {
    NSURL *workDirectory = self.temporaryDirectory;
    NSURL *requestURL = [workDirectory URLByAppendingPathComponent:@"identity.csr"];
    NSURL *configURL = [workDirectory URLByAppendingPathComponent:@"openssl.cnf"];
    NSURL *newCertificatesDirectory = [workDirectory URLByAppendingPathComponent:@"newcerts" isDirectory:YES];
    NSURL *databaseURL = [workDirectory URLByAppendingPathComponent:@"index.txt"];
    NSURL *databaseAttributesURL = [workDirectory URLByAppendingPathComponent:@"index.txt.attr"];
    NSURL *serialURL = [workDirectory URLByAppendingPathComponent:@"serial"];

    if (![[NSFileManager defaultManager] createDirectoryAtURL:newCertificatesDirectory withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:error]) {
        return NO;
    }
    [@"" writeToURL:databaseURL atomically:YES encoding:NSUTF8StringEncoding error:error];
    [@"unique_subject = no\n" writeToURL:databaseAttributesURL atomically:YES encoding:NSUTF8StringEncoding error:error];
    [@"1000\n" writeToURL:serialURL atomically:YES encoding:NSUTF8StringEncoding error:error];

    NSString *directoryPath = workDirectory.path;
    NSString *configuration = [NSString stringWithFormat:
        @"[ ca ]\n"
         "default_ca = CA_default\n"
         "[ CA_default ]\n"
         "database = %@/index.txt\n"
         "new_certs_dir = %@/newcerts\n"
         "serial = %@/serial\n"
         "private_key = %@/identity-private.pem\n"
         "certificate = %@/identity-certificate.pem\n"
         "default_md = sha256\n"
         "policy = policy_any\n"
         "default_days = 3650\n"
         "[ policy_any ]\n"
         "commonName = supplied\n"
         "[ v3_ca ]\n"
         "basicConstraints = critical,CA:TRUE\n"
         "keyUsage = critical,digitalSignature,keyEncipherment,keyCertSign\n"
         "extendedKeyUsage = serverAuth,clientAuth\n",
        directoryPath, directoryPath, directoryPath, directoryPath, directoryPath];
    if (![configuration writeToURL:configURL atomically:YES encoding:NSUTF8StringEncoding error:error]) {
        return NO;
    }

    NSURL *workPrivateKeyURL = [workDirectory URLByAppendingPathComponent:@"identity-private.pem"];
    NSURL *workCertificateURL = [workDirectory URLByAppendingPathComponent:@"identity-certificate.pem"];
    BOOL generated = [self runOpenSSLWithArguments:@[@"req", @"-new", @"-newkey", @"rsa:2048", @"-sha256", @"-nodes", @"-subj", @"/CN=LocalSend User", @"-keyout", workPrivateKeyURL.path, @"-out", requestURL.path] error:error];
    if (generated) {
        generated = [self runOpenSSLWithArguments:@[@"ca", @"-selfsign", @"-batch", @"-config", configURL.path, @"-in", requestURL.path, @"-keyfile", workPrivateKeyURL.path, @"-out", workCertificateURL.path, @"-startdate", @"000101000000Z", @"-enddate", @"491231235959Z", @"-extensions", @"v3_ca"] error:error];
    }
    if (generated) {
        generated = [self runOpenSSLWithArguments:@[@"x509", @"-in", workCertificateURL.path, @"-outform", @"DER", @"-out", certificateDERURL.path] error:error];
    }
    if (!generated) {
        return NO;
    }

    NSData *privateKeyData = [NSData dataWithContentsOfURL:workPrivateKeyURL];
    NSData *certificatePEMData = [NSData dataWithContentsOfURL:workCertificateURL];
    NSData *certificateDERData = [NSData dataWithContentsOfURL:certificateDERURL];
    if (privateKeyData.length == 0 || certificatePEMData.length == 0 || certificateDERData.length == 0) {
        if (error) {
            *error = [self errorWithCode:2 message:@"OpenSSL did not produce the certificate identity files."];
        }
        return NO;
    }
    self.privateKeyPEM = [[NSString alloc] initWithData:privateKeyData encoding:NSUTF8StringEncoding];

    if (![privateKeyData writeToURL:privateKeyURL options:NSDataWritingAtomic error:error] ||
        ![certificatePEMData writeToURL:certificateURL options:NSDataWritingAtomic error:error] ||
        ![certificateDERData writeToURL:certificateDERURL options:NSDataWritingAtomic error:error]) {
        return NO;
    }
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:privateKeyURL.path error:nil];
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0644} ofItemAtPath:certificateURL.path error:nil];
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0644} ofItemAtPath:certificateDERURL.path error:nil];

    return [self importIdentityFromPrivateKeyURL:privateKeyURL certificateURL:certificateURL certificateDERData:certificateDERData error:error];
}

- (BOOL)importIdentityFromPrivateKeyURL:(NSURL *)privateKeyURL certificateURL:(NSURL *)certificateURL certificateDERData:(NSData *)certificateDERData error:(NSError **)error {
    NSString *pkcs12Passphrase = [NSUUID UUID].UUIDString;
    NSURL *pkcs12URL = [self.temporaryDirectory URLByAppendingPathComponent:@"identity.p12"];
    BOOL exported = [self runOpenSSLWithArguments:@[@"pkcs12", @"-export", @"-in", certificateURL.path, @"-inkey", privateKeyURL.path, @"-out", pkcs12URL.path, @"-passout", [@"pass:" stringByAppendingString:pkcs12Passphrase]] error:error];
    NSData *pkcs12Data = exported ? [NSData dataWithContentsOfURL:pkcs12URL] : nil;
    if (pkcs12Data.length == 0) {
        if (error && *error == nil) {
            *error = [self errorWithCode:3 message:@"OpenSSL did not produce a PKCS#12 identity."];
        }
        return NO;
    }

    SecTrustedApplicationRef trustedApplication = NULL;
    SecAccessRef access = NULL;
    CFArrayRef trustedApplications = NULL;
    NSString *applicationPath = [[NSBundle mainBundle] executablePath];
    OSStatus status = SecTrustedApplicationCreateFromPath(applicationPath.fileSystemRepresentation, &trustedApplication);
    if (status == errSecSuccess && trustedApplication != NULL) {
        const void *values[] = {trustedApplication};
        trustedApplications = CFArrayCreate(kCFAllocatorDefault, values, 1, &kCFTypeArrayCallBacks);
        status = SecAccessCreate(CFSTR("LocalSend TLS identity"), trustedApplications, &access);
    }

    CFArrayRef importedItems = NULL;
    if (status == errSecSuccess && access != NULL) {
        NSDictionary *options = @{
            (__bridge id)kSecImportExportPassphrase: pkcs12Passphrase,
            (__bridge id)kSecImportExportKeychain: (__bridge id)_keychain,
            (__bridge id)kSecImportExportAccess: (__bridge id)access
        };
        status = SecPKCS12Import((__bridge CFDataRef)pkcs12Data, (__bridge CFDictionaryRef)options, &importedItems);
    }
    if (status != errSecSuccess || importedItems == NULL || CFArrayGetCount(importedItems) == 0) {
        if (error) {
            *error = [self errorWithCode:(NSInteger)status message:@"The certificate identity could not be imported into the temporary keychain."];
        }
        if (importedItems != NULL) CFRelease(importedItems);
        if (access != NULL) CFRelease(access);
        if (trustedApplications != NULL) CFRelease(trustedApplications);
        if (trustedApplication != NULL) CFRelease(trustedApplication);
        return NO;
    }

    NSDictionary *firstItem = (__bridge NSDictionary *)CFArrayGetValueAtIndex(importedItems, 0);
    SecIdentityRef identity = (__bridge SecIdentityRef)firstItem[(__bridge id)kSecImportItemIdentity];
    if (identity != NULL) {
        CFRetain(identity);
        _identity = identity;
        status = SecIdentityCopyCertificate(identity, &_certificate);
    } else {
        status = errSecItemNotFound;
    }

    if (status == errSecSuccess && _certificate != NULL) {
        CFDataRef copiedData = SecCertificateCopyData(_certificate);
        self.certificateData = CFBridgingRelease(copiedData);
        if (![self certificateDataIsCompatible:self.certificateData] || ![self.certificateData isEqualToData:certificateDERData]) {
            status = errSecDecode;
        } else {
            self.fingerprint = [self fingerprintForCertificateData:self.certificateData];
        }
    }

    CFRelease(importedItems);
    if (access != NULL) CFRelease(access);
    if (trustedApplications != NULL) CFRelease(trustedApplications);
    if (trustedApplication != NULL) CFRelease(trustedApplication);

    if (status != errSecSuccess) {
        if (error) {
            *error = [self errorWithCode:(NSInteger)status message:@"The imported certificate identity is not usable for TLS."];
        }
        return NO;
    }
    return YES;
}

- (BOOL)certificateDataIsCompatible:(NSData *)certificateData {
    if (certificateData.length == 0) {
        return NO;
    }
    SecCertificateRef certificate = SecCertificateCreateWithData(kCFAllocatorDefault, (__bridge CFDataRef)certificateData);
    if (certificate == NULL) {
        return NO;
    }
    NSString *subject = CFBridgingRelease(SecCertificateCopySubjectSummary(certificate));
    CFRelease(certificate);
    return [subject isEqualToString:LSIdentityCommonName];
}

- (BOOL)runOpenSSLWithArguments:(NSArray<NSString *> *)arguments error:(NSError **)error {
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = @"/usr/bin/openssl";
    task.arguments = arguments;
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;

    @try {
        [task launch];
    } @catch (NSException *exception) {
        if (error) {
            *error = [self errorWithCode:4 message:exception.reason ?: @"OpenSSL could not be started."];
        }
        return NO;
    }

    NSData *diagnosticData = [[pipe fileHandleForReading] readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus == 0) {
        return YES;
    }

    NSString *diagnostic = [[NSString alloc] initWithData:diagnosticData encoding:NSUTF8StringEncoding];
    if (error) {
        *error = [self errorWithCode:task.terminationStatus message:diagnostic.length > 0 ? diagnostic : @"OpenSSL could not create the local certificate."];
    }
    return NO;
}

- (NSString *)fingerprintForCertificateData:(NSData *)certificateData {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(certificateData.bytes, (CC_LONG)certificateData.length, digest);
    NSMutableString *fingerprint = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSUInteger index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) {
        [fingerprint appendFormat:@"%02X", digest[index]];
    }
    return fingerprint;
}

- (NSError *)errorWithCode:(NSInteger)code message:(NSString *)message {
    return [NSError errorWithDomain:LSIdentityErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: message ?: @"The secure identity could not be loaded."}];
}

- (void)dealloc {
    if (_identity != NULL) {
        CFRelease(_identity);
    }
    if (_certificate != NULL) {
        CFRelease(_certificate);
    }
    if (_keychain != NULL) {
        SecKeychainDelete(_keychain);
        CFRelease(_keychain);
    }
    if (self.temporaryDirectory) {
        [[NSFileManager defaultManager] removeItemAtURL:self.temporaryDirectory error:nil];
    }
}

@end

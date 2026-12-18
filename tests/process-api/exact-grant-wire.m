#import "../../ShellWorkers/ProcessGrantWire.h"
#include <stdio.h>

int main(void) {
    @autoreleasepool {
        int directory = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        int readable = open("/dev/null", O_RDONLY | O_CLOEXEC);
        if (directory < 0 || readable < 0) return 1;
        const ashell_process_grant_slot sources[] = {
            {{readable, 0, ASHELL_GRANT_ACCESS_EXPLICIT}, NULL},
            {{directory, 8, ASHELL_GRANT_DIRECTORY | FD_CLOEXEC}, "/workspace"},
        };
        NSData *metadata;
        NSArray<NSFileHandle *> *handles;
        if (ashell_encode_exact_process_grant(sources, 2, directory, &metadata, &handles)) return 2;
        close(directory);
        close(readable);
        ashell_process_grant_slot decoded[ASHELL_PROCESS_DESCRIPTOR_LIMIT];
        size_t count;
        int cwd;
        if (ashell_decode_exact_process_grant(metadata, handles, decoded, &count, &cwd)) return 3;
        if (count != 2 || decoded[0].descriptor.slot != 0 || decoded[1].descriptor.slot != 8 ||
            decoded[0].descriptor.flags != ASHELL_GRANT_ACCESS_EXPLICIT || strcmp(decoded[1].label, "/workspace") ||
            cwd < 0 || cwd == decoded[1].descriptor.fd) return 4;
        ashell_owned_process_grant received;
        if (ashell_copy_exact_process_grant(decoded, count, cwd, &received)) return 5;
        ashell_close_process_grant(&received);
        NSMutableData *malformed = [metadata mutableCopy];
        const unsigned char unexpected = 2;
        [malformed appendBytes:&unexpected length:1];
        if (ashell_decode_exact_process_grant(malformed, handles, decoded, &count, &cwd) != EINVAL || count || cwd != -1) return 6;
        malformed.length = metadata.length;
        unsigned char *bytes = malformed.mutableBytes;
        bytes[metadata.length-2] = 0;
        if (ashell_decode_exact_process_grant(malformed, handles, decoded, &count, &cwd) != EINVAL) return 7;
        bytes[metadata.length-2] = 0xFF;
        if (ashell_decode_exact_process_grant(malformed, handles, decoded, &count, &cwd) != EILSEQ) return 8;
        if (ashell_decode_exact_process_grant(metadata, @[], decoded, &count, &cwd) != EINVAL) return 9;
        if (ashell_encode_exact_process_grant(NULL, 0, -1, &metadata, &handles)) return 10;
        if (ashell_decode_exact_process_grant(metadata, handles, decoded, &count, &cwd) || count || cwd != -1) return 11;
        NSMutableArray<NSString *> *environment = [NSMutableArray arrayWithCapacity:4097];
        for (int i = 0; i < 4096; i++) [environment addObject:[NSString stringWithFormat:@"K%d=%d", i, i]];
        const char *vector[4097] = {[4096] = "sentinel"};
        if (ashell_decode_native_spawn_environment(environment, vector) || !vector[0] || !vector[4095] ||
            strcmp(vector[0], "K0=0") || strcmp(vector[4095], "K4095=4095") || vector[4096]) return 12;
        [environment addObject:@"NEXT=value"];
        if (ashell_decode_native_spawn_environment(environment, vector) != E2BIG) return 13;

        // Two ASCII prefix bytes, 131070 two-byte characters, one ASCII byte and a NUL.
        NSString *multibyte = [@"K=" stringByPaddingToLength:131072 withString:@"\u00e9" startingAtIndex:0];
        NSString *exact = [multibyte stringByAppendingString:@"x"];
        vector[1] = "sentinel";
        if (ashell_decode_native_spawn_environment(@[exact], vector) || !vector[0] ||
            strlen(vector[0]) != 262143 || vector[1]) return 14;
        if (ashell_decode_native_spawn_environment(@[[exact stringByAppendingString:@"x"]], vector) != E2BIG) return 15;
        if (ashell_decode_native_spawn_environment(@[exact, @"K="], vector) != E2BIG) return 16;

        unichar embeddedNul[] = {'K', '=', 0, 'x'};
        NSString *embedded = [NSString stringWithCharacters:embeddedNul length:4];
        if (ashell_decode_native_spawn_environment(@[embedded], vector) != EINVAL ||
            ashell_decode_native_spawn_environment(@[@"missing_equals"], vector) != EINVAL ||
            ashell_decode_native_spawn_environment(@[@"=empty_name"], vector) != EINVAL) return 17;

        unichar unpairedSurrogate[] = {'K', '=', 0xD800};
        NSString *invalid = [NSString stringWithCharacters:unpairedSurrogate length:3];
        if (ashell_decode_native_spawn_environment(@[invalid], vector) != EILSEQ) return 18;
        NSString *oversized = [invalid stringByPaddingToLength:262144 withString:@"x" startingAtIndex:0];
        if (ashell_decode_native_spawn_environment(@[oversized], vector) != E2BIG) return 19;
        const char *legacy[257];
        NSString *legacyOversized = [invalid stringByPaddingToLength:131072 withString:@"x" startingAtIndex:0];
        if (decode_process_vector(@[legacyOversized], NO, legacy) != EILSEQ) return 20;

        // Two 131071-byte entries plus two NULs fill the byte budget.
        NSString *first = [@"A=" stringByPaddingToLength:131071 withString:@"x" startingAtIndex:0];
        NSString *second = [@"B=" stringByPaddingToLength:131071 withString:@"x" startingAtIndex:0];
        vector[2] = "sentinel";
        if (ashell_decode_native_spawn_environment(@[first, second], vector) || !vector[0] || !vector[1] ||
            strlen(vector[0]) != 131071 || strlen(vector[1]) != 131071 || vector[2]) return 21;
        if (ashell_decode_native_spawn_environment(@[first, [second stringByAppendingString:@"x"]], vector) != E2BIG) return 22;
        puts("exact-process-grant-wire-ok");
    }
    return 0;
}

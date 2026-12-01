#ifndef HERDR_PROCESS_CAPABILITIES_H
#define HERDR_PROCESS_CAPABILITIES_H

#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <string.h>
#include <sys/stat.h>

#include "herdr_pane.h"

// This capability identifies a readable image, not a command name or a
// guest slot. Format validation belongs to the selected engine.
static inline int herdr_check_process_executable(int fd) {
    struct stat attributes;
    if (fstat(fd, &attributes)) return errno;
    if (!S_ISREG(attributes.st_mode)) return EINVAL;
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0) return errno;
    return (flags & O_ACCMODE) == O_WRONLY || (flags & O_EVTONLY) ? EACCES : 0;
}

static inline int herdr_check_unannotated_descriptor(herdr_process_descriptor entry) {
    struct stat attributes;
    if (!fstat(entry.fd, &attributes)) return S_ISDIR(attributes.st_mode) ? EINVAL : 0;
    int error = errno;
    // ExtensionKit can deny vnode metadata on an already-open output file.
    // A write-capable Darwin descriptor cannot be a directory. Accept only
    // inherited output streams here, without reopening or widening access.
    if (error == EPERM && (entry.slot == 1 || entry.slot == 2)) {
        int flags = fcntl(entry.fd, F_GETFL);
        if (flags >= 0 && !(flags & O_EVTONLY) &&
            ((flags & O_ACCMODE) == O_WRONLY || (flags & O_ACCMODE) == O_RDWR)) return 0;
    }
    return error;
}

static inline bool herdr_process_table_is_exact(const void *metadata, size_t size) {
    herdr_process_directory_slot marker;
    if (!metadata || size < sizeof(marker)) return false;
    memcpy(&marker, metadata, sizeof(marker));
    return marker.slot == -1 && marker.name_size == HERDR_PROCESS_EXACT_FDS;
}

// Both inputs are ordered by guest slot. The label is metadata, never a grant
// to reopen a host path. If requested, also stage the records which survive exec.
static inline int herdr_validate_directory_metadata(const herdr_process_descriptor *descriptors, size_t count,
                                                    const void *metadata, size_t size, bool complete,
                                                    void *retained, size_t *retained_size) {
    if (retained_size) *retained_size = 0;
    if (size > HERDR_PROCESS_DIRECTORY_METADATA_LIMIT) return E2BIG;
    if ((size && !metadata) || (count && !descriptors)) return EINVAL;
    const uint8_t *bytes = metadata;
    size_t next = 0, offset = 0, written = 0;
    int previous = 2; // stdio is not a directory capability
    while (offset < size) {
        size_t start = offset;
        herdr_process_directory_slot directory;
        if (size - offset < sizeof(directory)) return EINVAL;
        memcpy(&directory, bytes + offset, sizeof(directory));
        offset += sizeof(directory);
        if (!start && directory.slot == -1 &&
            (directory.name_size == HERDR_PROCESS_EXACT_PREOPENS || directory.name_size == HERDR_PROCESS_EXACT_FDS)) {
            if (retained) {
                memcpy(retained, bytes, offset);
                written = offset;
            }
            continue;
        }
        if (directory.slot <= previous) return EINVAL;
        while (next < count && descriptors[next].slot < directory.slot) {
            if (complete) {
                int error = herdr_check_unannotated_descriptor(descriptors[next]);
                if (error) return error;
            }
            next++;
        }
        if (next == count || descriptors[next].slot != directory.slot) return EINVAL;
        const herdr_process_descriptor entry = descriptors[next++];
        if (entry.flags & HERDR_PROCESS_ACCESS) return EINVAL;
        struct stat attributes;
        if (fstat(entry.fd, &attributes)) return errno;
        if (!S_ISDIR(attributes.st_mode)) return ENOTDIR;
        if (directory.name_size != -1) {
            if (directory.name_size < 1 || (size_t)directory.name_size > size - offset) return EINVAL;
            const char *label = (const char *)bytes + offset;
            size_t length = (size_t)directory.name_size - 1;
            if (label[length] || memchr(label, 0, length)) return EINVAL;
            if (![[NSString alloc] initWithBytes:label length:length encoding:NSUTF8StringEncoding]) return EILSEQ;
            offset += (size_t)directory.name_size;
        }
        if (retained && !(entry.flags & FD_CLOEXEC)) {
            memcpy((uint8_t *)retained + written, bytes + start, offset - start);
            written += offset - start;
        }
        previous = directory.slot;
    }
    if (complete) for (; next < count; next++) {
        int error = herdr_check_unannotated_descriptor(descriptors[next]);
        if (error) return error;
    }
    if (retained_size) *retained_size = written;
    return 0;
}

#endif

/*
 * Pipeline archives: compiled Metal pipelines kept in MTLBinaryArchive files
 *
 * Copyright 2026 Evan Xia
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA 02110-1301, USA
 */

/* Metal keeps the GPU code it compiles for a process in one shader cache folder (see
 * WINE_METAL_SHADER_CACHE in ntdll), and keeps at most 1 GiB there, then nothing more.
 * Phantom Blade Zero's Unreal Engine creates some 74,000 pipelines at every start: the
 * 38,000 that didn't fit were compiled again at every start (five minutes of "compiling
 * shaders"), and in game, as stutter.
 *
 * So pipelines that a D3DMetal game creates through the device (render, compute and mesh
 * pipelines with a descriptor) and that Metal had to compile go into MTLBinaryArchive files
 * of our own, and come from there next time. What MTLBinaryArchive does, measured:
 * - opening a file re-reads every pipeline in it, in time growing faster than their number
 *   (2,500 of this game's pipelines took 10 to 16 s, 400 took 0.16 s), and a lookup asks
 *   every archive it is given in turn (2.6 ms to miss in 17 files);
 * - adding a pipeline takes it from Metal's cache when it is there (0.2 ms), and compiles
 *   it again when it isn't, as when that cache is full;
 * - an archive works in a folder of its own (gpuarchiver-*, in the shader cache folder),
 *   made at its first addition and never deleted; its 10 MiB index takes about 7,000 of
 *   this game's pipelines, then additions fail ("MDB_MAP_FULL"), and writing such an
 *   archive crashed inside Metal;
 * - lookups in an archive wait while it is written;
 * - an archive takes about 60 KB a pipeline: it keeps the intermediate code too.
 * Hence:
 * - each pipeline gets a fingerprint, from its functions' bitcode hashes (as Metal keys
 *   archives) and the state that makes variants of them; each file has an index of the
 *   fingerprints in it, and a pipeline is only looked up in the files whose index has its
 *   fingerprint. A fingerprint shared by different pipelines costs a lookup that misses;
 * - only the sidecar indexes are read at start. One read archive is opened on demand.
 *   A single nonblocking gate covers opening, using and replacing it: competing calls
 *   use ordinary Metal rather than keeping evicted archives alive on other threads;
 * - a pipeline missing from the files is added to the current archive before being created
 *   from it, when recent creations show that Metal is compiling (its cache didn't have
 *   them); otherwise it is created as usual, and added after if that took over COMPILED_MS
 *   (compiled again, but only until creations show compiling again);
 * - one mutable archive is shared by capture, the write queue and serialization. A
 *   replacement cannot be created until the writer has released it. We flush when full,
 *   idle or old; at exit an unsaved tail is expendable. We never wait for Metal at exit;
 * - pressure, 192 MiB of measured growth during archive work, or a process footprint
 *   of one third of RAM (at most 8 GiB) disables optional work for the rest of the run;
 * - shared files and Metal's gpuarchiver-* folders have no provable process ownership.
 *   Never sweep them. A single cooperating writer per build/GPU stops at the disk limit
 *   and only cleans up files in its own newly created staging directory.
 *
 * WINE_METAL_ARCHIVE=1 explicitly enables this experiment; WINEMAC_LOG_ARCHIVE=1 logs it.
 */

#ifndef METAL_ARCHIVE_STANDALONE
#include "config.h"
#include "macdrv_cocoa.h"
#endif

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

#define COMPILED_MS          8          /* longer than a hit in Metal's cache */
#define ROTATE_PIPELINES     128
#define ROTATE_QUIET_SECONDS 15
#define ROTATE_AGE_SECONDS   600
#define MAX_BYTES            (12ULL << 30) /* published archives on disk, not RAM */
#define MAX_FILE_BYTES       (32U << 20)  /* input admission only */
#define MAX_ARCHIVE_GROWTH   (192ULL << 20)
#define MAX_PROCESS_BYTES    (8ULL << 30)
#define MAX_FILE_KEYS        1024         /* also admits the old 500-pipeline shards */
#define MAX_FILES            2048
#define INDEX_SLOTS          (1U << 18)   /* at most half full */
#define INDEX_MAGIC          0x31584449454e4957ULL  /* "WINEIDX1" */
#define MAX_FOUND            4

enum pso_kind { PSO_RENDER, PSO_COMPUTE, PSO_MESH, PSO_KINDS };
typedef id (*pso_imp)(id, SEL, id, MTLPipelineOption, id *, NSError **);

typedef struct { unsigned char bytes[32]; } hash32;

/* Metal.framework, not in its headers */
extern NSString *MTLGetShaderCachePath(void);

@interface NSObject (WineMetalFunctionHash)
- (const hash32 *)bitCodeHash;
- (const hash32 *)functionConstantSpecializationHash;
@end

/* Metal may keep a reference after our descriptor and cache entry are gone.
 * The slot belongs to the actual object, not just to our last strong reference. */
@interface WineMetalArchiveLease : NSObject
{
@public
    atomic_bool *slot;
}
@end

@implementation WineMetalArchiveLease
- (void)dealloc
{
    atomic_store(slot, false);
    [super dealloc];
}
@end

struct archive_file
{
    NSString *path;
    BOOL unavailable;
};

struct index_entry
{
    uint64_t key;
    unsigned int file;
};

static struct
{
    pthread_mutex_t gate;                 /* pipeline callers never wait for it */
    atomic_bool stopped, reader_live, writer_live;
    struct archive_file files[MAX_FILES], *reader_file;
    struct index_entry *index;
    unsigned int nb_files, index_count;
    id<MTLBinaryArchive> reader, current;
    uint64_t fingerprints[ROTATE_PIPELINES];
    unsigned int count;
    long long first_add, last_add;
    BOOL write_pending, write_failed;
    int writer_fd;                        /* lifetime flock; -1 in read-only processes */
    uint64_t disk_bytes, footprint_limit, last_footprint, last_peak, growth;
    id<MTLDevice> device;
    NSString *dir;
    long hits, added, opened, written;
    long long compiled_ticks;
    int compiling, log;
    dispatch_queue_t writer;
    pso_imp orig[PSO_KINDS];
} archive = { .gate = PTHREAD_MUTEX_INITIALIZER, .writer_fd = -1 };

static double ticks_per_second;

static long long now_ticks(void)
{
    return mach_absolute_time();
}

static void archive_log(const char *format, ...) __attribute__((format(printf, 1, 2)));
static void archive_log(const char *format, ...)
{
    va_list args;
    fputs("winemac archive: ", stderr);
    va_start(args, format);
    vfprintf(stderr, format, args);
    va_end(args);
}

static inline uint64_t mix(uint64_t h, uint64_t v)
{
    h += v + 0x9e3779b97f4a7c15ull;
    h = (h ^ (h >> 30)) * 0xbf58476d1ce4e5b9ull;
    h = (h ^ (h >> 27)) * 0x94d049bb133111ebull;
    return h ^ (h >> 31);
}

static BOOL mix_hash(uint64_t *h, const hash32 *hash)
{
    uint64_t words[4];
    int i;

    memcpy(words, hash, sizeof(words));
    if (!(words[0] | words[1] | words[2] | words[3])) return NO;
    for (i = 0; i < 4; i++) *h = mix(*h, words[i]);
    return YES;
}

/* a function by its bitcode, as Metal keys archives, and specialization */
static BOOL mix_function(uint64_t *h, id function)
{
    const hash32 *hash;

    if (!function)
    {
        *h = mix(*h, 1);
        return YES;
    }
    if (![function respondsToSelector:@selector(bitCodeHash)] || !(hash = [function bitCodeHash]) ||
        !mix_hash(h, hash))
        return NO;
    if ([function respondsToSelector:@selector(functionConstantSpecializationHash)] &&
        (hash = [function functionConstantSpecializationHash]))
        mix_hash(h, hash);
    return YES;
}

/* Apple GPUs blend in the fragment shader: attachments make variants of it */
static uint64_t mix_attachments(uint64_t h, MTLRenderPipelineColorAttachmentDescriptorArray *attachments)
{
    NSUInteger i;

    for (i = 0; i < 8; i++)
    {
        MTLRenderPipelineColorAttachmentDescriptor *a = attachments[i];
        if (!a.pixelFormat) continue;
        h = mix(h, i | (uint64_t)a.pixelFormat << 8 | (uint64_t)a.writeMask << 24 | (uint64_t)a.blendingEnabled << 32);
        if (a.blendingEnabled)
            h = mix(h, (uint64_t)a.rgbBlendOperation | (uint64_t)a.alphaBlendOperation << 8 |
                       (uint64_t)a.sourceRGBBlendFactor << 16 | (uint64_t)a.destinationRGBBlendFactor << 24 |
                       (uint64_t)a.sourceAlphaBlendFactor << 32 | (uint64_t)a.destinationAlphaBlendFactor << 40);
    }
    return h;
}

/* the same for the same pipeline in any process; 0 when its functions have no bitcode hash */
static uint64_t fingerprint(enum pso_kind kind, id desc)
{
    uint64_t h = mix(0, kind + 1);

    switch (kind)
    {
    case PSO_RENDER:
    {
        MTLRenderPipelineDescriptor *r = desc;
        if (!mix_function(&h, r.vertexFunction) || !mix_function(&h, r.fragmentFunction)) return 0;
        h = mix_attachments(h, r.colorAttachments);
        h = mix(h, (uint64_t)r.depthAttachmentPixelFormat | (uint64_t)r.stencilAttachmentPixelFormat << 16 |
                   (uint64_t)r.rasterSampleCount << 32 | (uint64_t)r.alphaToCoverageEnabled << 40 |
                   (uint64_t)r.inputPrimitiveTopology << 48);
        break;
    }
    case PSO_MESH:
    {
        MTLMeshRenderPipelineDescriptor *m = desc;
        if (!mix_function(&h, m.objectFunction) || !mix_function(&h, m.meshFunction) ||
            !mix_function(&h, m.fragmentFunction))
            return 0;
        h = mix_attachments(h, m.colorAttachments);
        h = mix(h, (uint64_t)m.depthAttachmentPixelFormat | (uint64_t)m.stencilAttachmentPixelFormat << 16 |
                   (uint64_t)m.rasterSampleCount << 32 | (uint64_t)m.alphaToCoverageEnabled << 40);
        break;
    }
    case PSO_COMPUTE:
    {
        MTLComputePipelineDescriptor *c = desc;
        if (!mix_function(&h, c.computeFunction)) return 0;
        h = mix(h, (uint64_t)c.maxTotalThreadsPerThreadgroup |
                   (uint64_t)c.threadGroupSizeIsMultipleOfThreadExecutionWidth << 32);
        break;
    }
    default:
        return 0;
    }
    return h ? h : 1;
}

static void stop_archive(const char *reason)
{
    if (!atomic_exchange(&archive.stopped, true)) archive_log("disabled for this run: %s\n", reason);
}

/* Under the gate. Charge changes in *physical footprint* during optional work, not
 * game allocations between calls. Concurrent Metal/game allocations cannot be attributed
 * exactly; these are stop thresholds at call boundaries, not a byte limit inside Metal. */
static BOOL budget_ok(void)
{
    struct rusage_info_v4 usage;
    uint64_t bytes, peak;
    int pressure;
    size_t len = sizeof(pressure);

    if (atomic_load(&archive.stopped)) return NO;
    if (sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &len, NULL, 0) || len != sizeof(pressure))
        stop_archive("cannot read system memory pressure");
    else if (pressure != DISPATCH_MEMORYPRESSURE_NORMAL)
        stop_archive("system memory pressure");
    else if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&usage))
        stop_archive("cannot read physical footprint");
    else
    {
        bytes = usage.ri_phys_footprint;
        peak = usage.ri_lifetime_max_phys_footprint;
        if (archive.last_footprint)
        {
            /* A new high-water mark can expose a spike already freed inside Metal. */
            if (peak > archive.last_peak && peak > archive.last_footprint &&
                peak - archive.last_footprint >= MAX_ARCHIVE_GROWTH - archive.growth)
                stop_archive("peak growth during archive work");
            if (bytes >= archive.last_footprint) archive.growth += bytes - archive.last_footprint;
            else archive.growth -= MIN(archive.growth, archive.last_footprint - bytes);
        }
        archive.last_footprint = bytes;
        archive.last_peak = peak;
        if (MAX(bytes, peak) >= archive.footprint_limit) stop_archive("process footprint budget");
        else if (archive.growth >= MAX_ARCHIVE_GROWTH) stop_archive("archive footprint growth budget");
    }
    return !atomic_load(&archive.stopped);
}

static void drop_current(void)
{
    [archive.current release];
    archive.current = nil;
    archive.count = 0;
}

static void discard_archives(void)
{
    [archive.reader release];
    archive.reader = nil;
    archive.reader_file = NULL;
    drop_current();
    while (archive.nb_files) [archive.files[--archive.nb_files].path release];
    free(archive.index);
    archive.index = NULL;
    archive.index_count = 0;
    [archive.dir release];
    archive.dir = nil;
    if (archive.writer_fd != -1)
    {
        close(archive.writer_fd);
        archive.writer_fd = -1;
    }
}

static void leave_gate(void)
{
    if (!budget_ok()) discard_archives();
    archive.last_footprint = 0;
    pthread_mutex_unlock(&archive.gate);
}

static void index_file(NSString *path, const uint64_t *keys, unsigned int count)
{
    unsigned int n, i, mask = INDEX_SLOTS - 1, file = archive.nb_files;

    if (file == MAX_FILES || count > INDEX_SLOTS / 2 - archive.index_count) return;
    archive.files[archive.nb_files++] = (struct archive_file){ .path = [path copy] };
    for (n = 0; n < count; n++)
    {
        if (!keys[n]) continue;
        for (i = keys[n] & mask; archive.index[i].key; i = (i + 1) & mask)
            if (archive.index[i].key == keys[n] && archive.index[i].file == file) break;
        if (archive.index[i].key) continue;
        archive.index[i] = (struct index_entry){ keys[n], file };
        archive.index_count++;
    }
}

static unsigned int index_find(uint64_t key, struct archive_file **found)
{
    unsigned int i, count = 0, mask = INDEX_SLOTS - 1;

    for (i = key & mask; archive.index[i].key && count < MAX_FOUND; i = (i + 1) & mask)
        if (archive.index[i].key == key) found[count++] = &archive.files[archive.index[i].file];
    return count;
}

static uint64_t file_size(NSString *path)
{
    struct stat st;
    return !lstat(path.fileSystemRepresentation, &st) && S_ISREG(st.st_mode) ? st.st_size : 0;
}

static id<MTLBinaryArchive> open_archive(NSString *path, NSError **error)
{
    MTLBinaryArchiveDescriptor *desc = [[MTLBinaryArchiveDescriptor alloc] init];
    WineMetalArchiveLease *lease;
    id<MTLBinaryArchive> ret;

    if (!desc) return nil;
    if (!(lease = [[WineMetalArchiveLease alloc] init]))
    {
        [desc release];
        return nil;
    }
    lease->slot = path ? &archive.reader_live : &archive.writer_live;
    atomic_store(lease->slot, true);
    if (path) desc.url = [NSURL fileURLWithPath:path];
    ret = [archive.device newBinaryArchiveWithDescriptor:desc error:error];
    if (ret) objc_setAssociatedObject(ret, lease->slot, lease, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [lease release];
    [desc release];
    return ret;
}

static id<MTLBinaryArchive> file_archive(struct archive_file *file)
{
    uint64_t size;

    if (file->unavailable || !budget_ok()) return nil;
    if (file == archive.reader_file) return archive.reader;
    @autoreleasepool
    {
        [archive.reader release];
        archive.reader = nil;
        archive.reader_file = NULL;
    }
    if (atomic_load(&archive.reader_live) || !budget_ok()) return nil;
    @autoreleasepool
    {
        NSError *error = nil;
        size = file_size(file->path);
        if (size && size <= MAX_FILE_BYTES && (archive.reader = open_archive(file->path, &error)))
        {
            archive.reader_file = file;
            archive.opened++;
        }
        else
        {
            file->unavailable = YES;
            archive_log("skipping %s: %s\n", file->path.fileSystemRepresentation,
                        error ? error.localizedDescription.UTF8String : "absent, oversized or unreadable");
        }
    }
    return budget_ok() ? archive.reader : nil;
}

/* how much recent creations compiled, as a pipeline compiled or came from Metal's cache */
static void note_compiled(BOOL compiled)
{
    int value = archive.compiling;
    archive.compiling = compiled ? value + ((1024 - value) >> 3) : value - (value >> 3);
}

static BOOL add_pipeline(id<MTLBinaryArchive> a, enum pso_kind kind, id desc, NSError **error)
{
    switch (kind)
    {
    case PSO_RENDER: return [a addRenderPipelineFunctionsWithDescriptor:desc error:error];
    case PSO_COMPUTE: return [a addComputePipelineFunctionsWithDescriptor:desc error:error];
    case PSO_MESH:
        if (@available(macOS 15.0, *)) return [a addMeshRenderPipelineFunctionsWithDescriptor:desc error:error];
        return NO;
    default: return NO;
    }
}

static BOOL write_index(NSString *path, const uint64_t *keys, unsigned int count)
{
    uint64_t header[2] = { INDEX_MAGIC, count };
    FILE *f = fopen(path.fileSystemRepresentation, "wbx");
    BOOL ok;

    if (!f) return NO;
    ok = fwrite(header, sizeof(header), 1, f) == 1 && fwrite(keys, sizeof(*keys), count, f) == count;
    return !fclose(f) && ok;
}

static unsigned int read_index(NSString *path, uint64_t keys[MAX_FILE_KEYS])
{
    uint64_t header[2];
    struct stat st;
    unsigned int count = 0;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    FILE *f;

    if (fd == -1) return 0;
    if (!(f = fdopen(fd, "rb")))
    {
        close(fd);
        return 0;
    }
    if (!fstat(fd, &st) && S_ISREG(st.st_mode) && fread(header, sizeof(header), 1, f) == 1 &&
        header[0] == INDEX_MAGIC && header[1] && header[1] <= MAX_FILE_KEYS &&
        (uint64_t)st.st_size == sizeof(header) + header[1] * sizeof(*keys) &&
        fread(keys, sizeof(*keys), header[1], f) == header[1])
        count = header[1];
    fclose(f);
    return count;
}

static BOOL can_capture(void)
{
    return !archive.write_pending && !archive.write_failed && archive.writer_fd != -1 &&
           (archive.current || !atomic_load(&archive.writer_live)) &&
           archive.count < ROTATE_PIPELINES && archive.nb_files < MAX_FILES &&
           archive.index_count <= INDEX_SLOTS / 2 - ROTATE_PIPELINES &&
           archive.disk_bytes < MAX_BYTES && !atomic_load(&archive.stopped);
}

static BOOL capture(enum pso_kind kind, id desc, uint64_t key)
{
    if (!can_capture() || !budget_ok()) return NO;
    @autoreleasepool
    {
        NSError *error = nil;
        if (!archive.current) archive.current = open_archive(nil, &error);
        if (!budget_ok()) return NO;
        if (!archive.current || !add_pipeline(archive.current, kind, desc, &error))
        {
            archive_log("capture disabled after Metal error: %s\n",
                        error ? error.localizedDescription.UTF8String : "no reason");
            archive.write_failed = YES;
            drop_current();  /* never serialize after a failed addition */
            return NO;
        }
        archive.last_add = now_ticks();
        if (!archive.count) archive.first_add = archive.last_add;
        archive.fingerprints[archive.count++] = key;
        archive.added++;
    }
    return budget_ok();
}

/* A sidecar is the commit marker. Publish without replacing existing names. All
 * unlinks, including after a partial publish, are confined to our own mkdtemp. */
static BOOL write_current(void)
{
    char staging[PATH_MAX];
    NSString *dir, *tmp, *tmp_index, *stem, *path, *index;
    NSError *error = nil;
    uint64_t size;
    BOOL ok = NO;

    if (![[archive.dir stringByAppendingPathComponent:@".write-XXXXXX"] getFileSystemRepresentation:staging
                                                                                         maxLength:sizeof(staging)] ||
        !mkdtemp(staging))
    {
        archive_log("cannot create private staging directory: %s\n", strerror(errno));
        return NO;
    }
    dir = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:staging length:strlen(staging)];
    tmp = [dir stringByAppendingPathComponent:@"shard.metalarchive"];
    tmp_index = [dir stringByAppendingPathComponent:@"shard.index"];
    stem = [archive.dir stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
    path = [stem stringByAppendingPathExtension:@"metalarchive"];
    index = [stem stringByAppendingPathExtension:@"index"];
    if (![archive.current serializeToURL:[NSURL fileURLWithPath:tmp] error:&error])
        archive_log("cannot serialize archive: %s\n", error ? error.localizedDescription.UTF8String : "no reason");
    else if (budget_ok())
    {
        size = file_size(tmp);
        if (!size || size > MAX_FILE_BYTES || size > MAX_BYTES - archive.disk_bytes)
            archive_log("capture stopped at shard or disk limit\n");
        else if (write_index(tmp_index, archive.fingerprints, archive.count) &&
                 !link(tmp.fileSystemRepresentation, path.fileSystemRepresentation) &&
                 !link(tmp_index.fileSystemRepresentation, index.fileSystemRepresentation))
        {
            archive.disk_bytes += size;
            index_file(path, archive.fingerprints, archive.count);
            archive.written++;
            if (archive.log)
                archive_log("%u pipelines written; %ld shards written, %ld opened on demand, %ld file hits\n",
                            archive.count, archive.written, archive.opened, archive.hits);
            ok = YES;
        }
        else archive_log("cannot publish archive: %s\n", strerror(errno));
    }
    if (unlink(tmp.fileSystemRepresentation) && errno != ENOENT) archive_log("cannot remove staged shard: %s\n", strerror(errno));
    if (unlink(tmp_index.fileSystemRepresentation) && errno != ENOENT) archive_log("cannot remove staged index: %s\n", strerror(errno));
    if (rmdir(staging)) archive_log("cannot remove staging directory: %s\n", strerror(errno));
    return ok;
}

/* The block borrows the single write slot, not a retained snapshot. It remains
 * unavailable until serialization, release and the writer's autorelease pool finish. */
static void queue_write(void)
{
    if (!archive.count || archive.write_pending || atomic_load(&archive.stopped)) return;
    archive.write_pending = YES;
    dispatch_async(archive.writer, ^{
        pthread_mutex_lock(&archive.gate);
        @autoreleasepool
        {
            if (budget_ok() && !write_current()) archive.write_failed = YES;
            drop_current();
        }
        archive.write_pending = NO;
        leave_gate();
    });
}

static void stop_at_exit(void)
{
    /* A Metal call may never return during teardown. Don't wait for it, release
     * objects from under it, or start a new asynchronous flush. */
    atomic_store(&archive.stopped, true);
}

static id try_archive(pso_imp orig, id self, SEL cmd, id desc, MTLPipelineOption options,
                      id *reflection, id<MTLBinaryArchive> a)
{
    id copy, ret, reflected = nil;

    @autoreleasepool
    {
        if (!(copy = [desc copy]))
        {
            stop_archive("cannot copy pipeline descriptor");
            return nil;
        }
        [copy setBinaryArchives:@[a]];
        ret = orig(self, cmd, copy, options | MTLPipelineOptionFailOnBinaryArchiveMiss, reflection ? &reflected : NULL, NULL);
        [copy setBinaryArchives:nil];
        [copy release];
        if (ret) [reflected retain];
    }
    if (ret && reflection) *reflection = [reflected autorelease];
    return ret;
}

static id create_pipeline(enum pso_kind kind, id self, SEL cmd, id desc, MTLPipelineOption options,
                          id *reflection, NSError **error)
{
    pso_imp orig = archive.orig[kind];
    struct archive_file *found[MAX_FOUND];
    id<MTLBinaryArchive> reader;
    unsigned int i, count;
    long long start;
    BOOL slow;
    uint64_t fp;
    id ret = nil;

    if (atomic_load(&archive.stopped) || self != archive.device || !desc ||
        (options & MTLPipelineOptionFailOnBinaryArchiveMiss) || [[desc binaryArchives] count] ||
        pthread_mutex_trylock(&archive.gate))
        return orig(self, cmd, desc, options, reflection, error);

    if (!budget_ok() || !(fp = fingerprint(kind, desc))) goto done;
    count = index_find(fp, found);
    for (i = 0; i < count; i++)
    {
        if (!(reader = file_archive(found[i])))
        {
            /* Still retained outside our cache. Don't recapture an indexed pipeline
             * just because we couldn't replace the reader this time. */
            if (!archive.reader && atomic_load(&archive.reader_live)) goto done;
            continue;
        }
        if ((ret = try_archive(orig, self, cmd, desc, options, reflection, reader)))
        {
            archive.hits++;
            goto done;
        }
    }
    if (!can_capture()) goto done;
    if (archive.compiling > 512)
    {
        start = now_ticks();
        if (capture(kind, desc, fp))
        {
            note_compiled(now_ticks() - start > archive.compiled_ticks);
            ret = try_archive(orig, self, cmd, desc, options, reflection, archive.current);
            if (archive.count == ROTATE_PIPELINES) queue_write();
        }
        goto done;
    }
    leave_gate();

    start = now_ticks();
    ret = orig(self, cmd, desc, options, reflection, error);
    slow = now_ticks() - start > archive.compiled_ticks;
    if (ret && !atomic_load(&archive.stopped) && !pthread_mutex_trylock(&archive.gate))
    {
        note_compiled(slow);
        if (slow && capture(kind, desc, fp) && archive.count == ROTATE_PIPELINES) queue_write();
        leave_gate();
    }
    return ret;
done:
    leave_gate();
    return ret ? ret : orig(self, cmd, desc, options, reflection, error);
}

static id create_render(id self, SEL cmd, id desc, MTLPipelineOption options, id *reflection, NSError **error)
{
    return create_pipeline(PSO_RENDER, self, cmd, desc, options, reflection, error);
}

static id create_compute(id self, SEL cmd, id desc, MTLPipelineOption options, id *reflection, NSError **error)
{
    return create_pipeline(PSO_COMPUTE, self, cmd, desc, options, reflection, error);
}

static id create_mesh(id self, SEL cmd, id desc, MTLPipelineOption options, id *reflection, NSError **error)
{
    return create_pipeline(PSO_MESH, self, cmd, desc, options, reflection, error);
}

/* the macOS build and GPU: archives made for one are no use with another */
static NSString *build_name(void)
{
    char build[64];
    size_t size = sizeof(build);

    if (sysctlbyname("kern.osversion", build, &size, NULL, 0)) return nil;
    return [[NSString stringWithFormat:@"%s %@", build, archive.device.name]
            stringByReplacingOccurrencesOfString:@"/" withString:@"-"];
}

static BOOL load_archives(NSString *base)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *build = build_name();
    uint64_t keys[MAX_FILE_KEYS], size;
    NSError *error = nil;
    struct dirent *entry;
    unsigned int count;
    DIR *dir;

    if (!build || !(archive.index = calloc(INDEX_SLOTS, sizeof(*archive.index))))
    {
        archive_log("cannot initialize catalog\n");
        return NO;
    }
    archive.dir = [[base stringByAppendingPathComponent:build] retain];
    if (![fm createDirectoryAtPath:archive.dir withIntermediateDirectories:YES attributes:nil error:&error] ||
        !(dir = opendir(archive.dir.fileSystemRepresentation)))
    {
        archive_log("cannot open catalog: %s\n", error ? error.localizedDescription.UTF8String : strerror(errno));
        return NO;
    }
    archive.writer_fd = openat(dirfd(dir), ".writer.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (archive.writer_fd == -1 || flock(archive.writer_fd, LOCK_EX | LOCK_NB))
    {
        archive_log("read-only catalog: %s\n", strerror(errno));
        if (archive.writer_fd != -1) close(archive.writer_fd);
        archive.writer_fd = -1;
    }
    while (budget_ok())
    {
        errno = 0;
        if (!(entry = readdir(dir)))
        {
            if (errno) stop_archive("cannot enumerate catalog");
            break;
        }
        @autoreleasepool
        {
            NSString *name = [fm stringWithFileSystemRepresentation:entry->d_name length:entry->d_namlen];
            NSString *path, *index;
            if (![name.pathExtension isEqualToString:@"metalarchive"]) continue;
            path = [archive.dir stringByAppendingPathComponent:name];
            size = file_size(path);
            archive.disk_bytes += MIN(size, MAX_BYTES - archive.disk_bytes);
            if (!size || size > MAX_FILE_BYTES || archive.nb_files == MAX_FILES || archive.index_count == INDEX_SLOTS / 2)
                continue;
            index = [path.stringByDeletingPathExtension stringByAppendingPathExtension:@"index"];
            if ((count = read_index(index, keys))) index_file(path, keys, count);
        }
    }
    closedir(dir);
    if (archive.log)
        archive_log("indexed %u files, %u fingerprints; no archives opened\n", archive.nb_files, archive.index_count);
    return budget_ok();
}

static void maintain_archives(void)
{
    long long now;

    if (pthread_mutex_trylock(&archive.gate)) return;
    if (budget_ok() && archive.count && !archive.write_pending)
    {
        now = now_ticks();
        if (now - archive.last_add > ROTATE_QUIET_SECONDS * ticks_per_second ||
            now - archive.first_add > ROTATE_AGE_SECONDS * ticks_per_second)
            queue_write();
    }
    leave_gate();
}

static void handle_memory_pressure(void)
{
    stop_archive("system memory pressure notification");
    maintain_archives();
}

static void hook(Class cls, const char *name, enum pso_kind kind, IMP imp)
{
    Method m = class_getInstanceMethod(cls, sel_registerName(name));
    if (!m) return;
    archive.orig[kind] = (pso_imp)method_getImplementation(m);
    method_setImplementation(m, imp);
}

static BOOL start_maintenance(void)
{
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    dispatch_source_t pressure, timer;

    if (!(timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue))) return NO;
    pressure = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
                                      DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL, queue);
    if (!pressure)
    {
        dispatch_source_cancel(timer);
        dispatch_resume(timer);
        dispatch_release(timer);
        return NO;
    }
    dispatch_source_set_event_handler(pressure, ^{ @autoreleasepool { handle_memory_pressure(); } });
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 2 * NSEC_PER_SEC, NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{ @autoreleasepool { maintain_archives(); } });
    dispatch_resume(pressure);
    dispatch_resume(timer);
    return YES;
}

void macdrv_metal_archive_init(void)
{
    static atomic_flag once = ATOMIC_FLAG_INIT;
    const char *env = getenv("WINE_METAL_ARCHIVE"), *shader_cache = getenv("WINE_METAL_SHADER_CACHE");
    uint64_t physical;
    size_t size = sizeof(physical);
    NSString *cache;
    mach_timebase_info_data_t tb;
    Class cls;

    if (!env || strcmp(env, "1") || !shader_cache || !*shader_cache || atomic_flag_test_and_set(&once)) return;
    archive.log = (env = getenv("WINEMAC_LOG_ARCHIVE")) && atoi(env);
    if (sysctlbyname("hw.memsize", &physical, &size, NULL, 0) || size != sizeof(physical))
    {
        stop_archive("cannot determine system memory");
        return;
    }
    archive.footprint_limit = MIN(physical / 3, MAX_PROCESS_BYTES);
    if (!budget_ok()) return;
    mach_timebase_info(&tb);
    ticks_per_second = 1e9 * tb.denom / tb.numer;
    archive.compiled_ticks = COMPILED_MS * ticks_per_second / 1000;

    @autoreleasepool
    {
        archive.device = MTLCreateSystemDefaultDevice();
        if (![archive.device respondsToSelector:@selector(newBinaryArchiveWithDescriptor:error:)] ||
            !(cache = MTLGetShaderCachePath()) || !budget_ok() ||
            !load_archives([cache stringByAppendingPathComponent:@"wine-pipelines"]) || atexit(stop_at_exit)) goto failed;
        archive.writer = dispatch_queue_create("winemac.archive.writer", DISPATCH_QUEUE_SERIAL);
        archive.last_footprint = 0;
        if (!archive.writer || !start_maintenance())
        {
            stop_archive("cannot start archive maintenance");
            goto failed;
        }
        cls = object_getClass(archive.device);
        hook(cls, "newRenderPipelineStateWithDescriptor:options:reflection:error:", PSO_RENDER, (IMP)create_render);
        hook(cls, "newComputePipelineStateWithDescriptor:options:reflection:error:", PSO_COMPUTE, (IMP)create_compute);
        if (@available(macOS 15.0, *))
            hook(cls, "newRenderPipelineStateWithMeshDescriptor:options:reflection:error:", PSO_MESH, (IMP)create_mesh);
        return;
    }
failed:
    if (archive.writer) dispatch_release(archive.writer);
    discard_archives();
    [archive.device release];
    archive.device = nil;
}

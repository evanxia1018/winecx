/*
 * Mac graphics driver hooks used by D3DMetal (part of the Apple Game Porting Toolkit)
 *
 * Copyright 2023 Brendan Shanks for CodeWeavers, Inc.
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

#if 0
#pragma makedep unix
#endif

#if defined(__x86_64__)

#include "config.h"

#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <pthread.h>
#include <sys/mman.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/mach_vm.h>

#include "ntstatus.h"
#define WIN32_NO_STATUS
#include "macdrv.h"
#include "shellapi.h"
#include "wine/server.h"

WINE_DEFAULT_DEBUG_CHANNEL(macdrv_d3dmtl);


/* WINEMAC_D3D12_TIMESTAMPS=RATE[@SECS[/RATE@SECS...]] (a trial, stage 1; not for play): Direct3D 12
 * timestamp queries for D3DMetal, which has none (EndQuery and ResolveQueryData of a timestamp only
 * log "Unsupported", GetTimestampFrequency says 60 Hz), so Unreal Engine's dynamic resolution never
 * sees the GPU's time. This stage only answers whether a game's dynamic resolution reacts once
 * timestamps come back, so the values are synthetic: a timestamp is the time it was recorded, on a
 * clock that runs RATE times as fast as real time (the rates taking turns, SECS seconds each, from
 * the first timestamp). Unreal records a frame's begin and end timestamps a frame apart, so at rate
 * 2 a 22 ms frame looks 44 ms long to it, at 0.25 5.5 ms. D3DMetal's method tables (its exported
 * <class>_GetVTable: the table the objects it makes get) are patched in place: its command queue's
 * GetTimestampFrequency (10 MHz, QueryPerformanceFrequency's) and GetClockCalibration, and both its
 * graphics command lists' EndQuery and ResolveQueryData for timestamps. ResolveQueryData writes the
 * values into the destination buffer right away (Map / Unmap): a game reads them only once the
 * command list has run. The methods are called straight from the game's code, with Windows'
 * calling convention. D3DMetal.framework is opened privately by D3DMetal's own libraries
 * (dlsym(RTLD_DEFAULT) doesn't see it), when Direct3D 12 makes its first device: patched as soon
 * as it is loaded (a dyld image callback, set up when winemac starts in the process), so before
 * a game has a queue to ask for the frequency (Unreal asks once, early), and again when D3DMetal
 * makes a swap chain's Metal device (macdrv_create_metal_device), if it put a table back.
 * WINEMAC_D3D12_TIMESTAMPS_LOG=1 prints, every 2 s, the rate, the calls, and the mean difference of
 * the timestamp pairs resolved together (Unreal's frame time). */
#define TS_FREQ 10000000ull
#define TS_QUERY_TYPE_TIMESTAMP 2
enum { TS_QUEUE_FREQUENCY = 16, TS_QUEUE_CALIBRATION = 17, TS_LIST_END_QUERY = 53, TS_LIST_RESOLVE = 54,
       TS_RESOURCE_MAP = 8, TS_RESOURCE_UNMAP = 9 };

/* in a Unix library WINAPI is the Unix calling convention */
#define TS_ABI __attribute__((ms_abi))

struct ts_range { SIZE_T begin, end; };
typedef void (TS_ABI *ts_end_query_fn)(void *, void *, UINT, UINT);
typedef void (TS_ABI *ts_resolve_fn)(void *, void *, UINT, UINT, UINT, void *, UINT64);
typedef HRESULT (TS_ABI *ts_map_fn)(void *, UINT, const struct ts_range *, void **);
typedef void (TS_ABI *ts_unmap_fn)(void *, UINT, const struct ts_range *);

static struct
{
    pthread_mutex_t lock;
    int enabled, log;
    double rate[8], secs[8];
    unsigned int phases;
    double start, last, fake;           /* real s at the first timestamp and the latest; the fake clock, s */
    struct { void **vtbl; void *orig[2]; } tables[8];   /* the tables patched, with the originals */
    unsigned int ntables;
    struct { void *heap; UINT64 *values; UINT size; } heaps[64];
    unsigned int nheaps, next_heap;
    double log_time, log_pair;
    unsigned int log_frequency, log_end, log_resolve, log_values, log_pairs, log_map_failed;
    unsigned int frequency_asks, calibrations;  /* in all */
} ts = { PTHREAD_MUTEX_INITIALIZER };

static pthread_once_t ts_once = PTHREAD_ONCE_INIT;

static void ts_init(void)
{
    const char *s = getenv("WINEMAC_D3D12_TIMESTAMPS");
    char *end;

    while (s && *s && ts.phases < 8)
    {
        double rate = strtod(s, &end), secs = 0;
        if (end == s || !(rate > 0 && rate <= 100)) break;
        s = end;
        if (*s == '@')
        {
            secs = strtod(s + 1, &end);
            s = end;
        }
        ts.rate[ts.phases] = rate;
        ts.secs[ts.phases++] = secs > 0 ? secs : 1e9;
        if (*s != '/') break;
        s++;
    }
    ts.enabled = ts.phases > 0;
    s = getenv("WINEMAC_D3D12_TIMESTAMPS_LOG");
    ts.log = ts.enabled && s && atoi(s) == 1;
}

static BOOL ts_enabled(void)
{
    pthread_once(&ts_once, ts_init);
    return ts.enabled;
}

/* mach_continuous_time, as Wine's QueryPerformanceCounter */
static double ts_seconds(void)
{
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_continuous_time() * tb.numer / tb.denom / 1e9;
}

/* lock held: the phase now, from the first timestamp */
static unsigned int ts_phase(double now)
{
    double period = 0, t;
    unsigned int i;

    for (i = 0; i < ts.phases; i++) period += ts.secs[i];
    t = fmod(now - ts.start, period);
    for (i = 0; i + 1 < ts.phases && t >= ts.secs[i]; i++) t -= ts.secs[i];
    return i;
}

/* lock held: the fake clock now, in ticks of TS_FREQ (never 0) */
static UINT64 ts_ticks(void)
{
    double now = ts_seconds();

    if (!ts.start) ts.start = ts.last = now;
    ts.fake += (now - ts.last) * ts.rate[ts_phase(now)];
    ts.last = now;
    return (UINT64)(ts.fake * TS_FREQ) + TS_FREQ;
}

/* lock held */
static void ts_log(void)
{
    double now = ts_seconds();

    if (!ts.log || now - ts.log_time < 2) return;
    if (ts.log_time)
        fprintf(stderr, "winemac d3d12 timestamps: %.3f rate %.2f, %u frequency asks, %u EndQuery, "
                "%u ResolveQueryData (%u values), %u pairs mean %.2f ms, %u Map failures\n", now * 1000,
                ts.start ? ts.rate[ts_phase(now)] : 0, ts.log_frequency, ts.log_end, ts.log_resolve,
                ts.log_values, ts.log_pairs, ts.log_pairs ? ts.log_pair * 1000 / ts.log_pairs : 0,
                ts.log_map_failed);
    ts.log_time = now;
    ts.log_pair = 0;
    ts.log_frequency = ts.log_end = ts.log_resolve = ts.log_values = ts.log_pairs = ts.log_map_failed = 0;
}

/* lock held: where query index of heap keeps its value, NULL if nowhere (and not grow) */
static UINT64 *ts_slot(void *heap, UINT index, BOOL grow)
{
    unsigned int i;

    for (i = 0; i < ts.nheaps; i++) if (ts.heaps[i].heap == heap) break;
    if (i == ts.nheaps)
    {
        if (!grow) return NULL;
        if (ts.nheaps < 64) i = ts.nheaps++;
        else
        {
            i = ts.next_heap++ % 64;
            free(ts.heaps[i].values);
            ts.heaps[i].values = NULL;
            ts.heaps[i].size = 0;
        }
        ts.heaps[i].heap = heap;
    }
    if (index >= ts.heaps[i].size)
    {
        UINT size = max(max(index + 1, ts.heaps[i].size * 2), 64);
        UINT64 *values;

        if (!grow || index >= (1u << 20) || !(values = realloc(ts.heaps[i].values, size * sizeof(*values))))
            return NULL;
        memset(values + ts.heaps[i].size, 0, (size - ts.heaps[i].size) * sizeof(*values));
        ts.heaps[i].values = values;
        ts.heaps[i].size = size;
    }
    return &ts.heaps[i].values[index];
}

/* the original of a patched slot (0 or 1) of obj's table */
static void *ts_original(void *obj, unsigned int which)
{
    void **vtbl = *(void ***)obj;
    unsigned int i, n = __atomic_load_n(&ts.ntables, __ATOMIC_ACQUIRE);

    for (i = 0; i < n; i++) if (ts.tables[i].vtbl == vtbl) return ts.tables[i].orig[which];
    return NULL;
}

static HRESULT TS_ABI ts_GetTimestampFrequency(void *queue, UINT64 *frequency)
{
    if (!frequency) return E_INVALIDARG;
    *frequency = TS_FREQ;
    pthread_mutex_lock(&ts.lock);
    ts.log_frequency++;
    /* the first: a game may ask only once, at its start */
    if (ts.log && !ts.frequency_asks++)
        fprintf(stderr, "winemac d3d12 timestamps: %.3f GetTimestampFrequency asked: %llu Hz\n", ts_seconds() * 1000, TS_FREQ);
    pthread_mutex_unlock(&ts.lock);
    return S_OK;
}

static HRESULT TS_ABI ts_GetClockCalibration(void *queue, UINT64 *gpu, UINT64 *cpu)
{
    if (!gpu || !cpu) return E_INVALIDARG;
    pthread_mutex_lock(&ts.lock);
    *gpu = ts_ticks();
    *cpu = (UINT64)(ts_seconds() * 1e7);
    if (ts.log && !ts.calibrations++)
        fprintf(stderr, "winemac d3d12 timestamps: %.3f GetClockCalibration asked: gpu %llu, cpu %llu\n",
                ts_seconds() * 1000, (unsigned long long)*gpu, (unsigned long long)*cpu);
    pthread_mutex_unlock(&ts.lock);
    return S_OK;
}

static void TS_ABI ts_EndQuery(void *list, void *heap, UINT type, UINT index)
{
    UINT64 *slot;

    if (type != TS_QUERY_TYPE_TIMESTAMP)
    {
        ts_end_query_fn orig = ts_original(list, 0);
        if (orig) orig(list, heap, type, index);
        return;
    }
    pthread_mutex_lock(&ts.lock);
    if ((slot = ts_slot(heap, index, TRUE))) *slot = ts_ticks();
    ts.log_end++;
    ts_log();
    pthread_mutex_unlock(&ts.lock);
}

static void TS_ABI ts_ResolveQueryData(void *list, void *heap, UINT type, UINT start, UINT count,
                                       void *dest, UINT64 offset)
{
    struct ts_range none = { 0, 0 }, written = { offset, offset + count * sizeof(UINT64) };
    UINT64 *values, *slot;
    void **resource_vtbl, *data = NULL;
    UINT i;

    if (type != TS_QUERY_TYPE_TIMESTAMP)
    {
        ts_resolve_fn orig = ts_original(list, 1);
        if (orig) orig(list, heap, type, start, count, dest, offset);
        return;
    }
    if (!dest || !count) return;
    resource_vtbl = *(void ***)dest;
    if (FAILED(((ts_map_fn)resource_vtbl[TS_RESOURCE_MAP])(dest, 0, &none, &data)) || !data)
    {
        pthread_mutex_lock(&ts.lock);
        ts.log_map_failed++;
        pthread_mutex_unlock(&ts.lock);
        return;
    }
    values = (UINT64 *)((char *)data + offset);
    pthread_mutex_lock(&ts.lock);
    for (i = 0; i < count; i++) values[i] = (slot = ts_slot(heap, start + i, FALSE)) ? *slot : 0;
    if (count == 2 && values[1] > values[0])
    {
        ts.log_pair += (double)(values[1] - values[0]) / TS_FREQ;
        ts.log_pairs++;
    }
    ts.log_resolve++;
    ts.log_values += count;
    pthread_mutex_unlock(&ts.lock);
    ((ts_unmap_fn)resource_vtbl[TS_RESOURCE_UNMAP])(dest, 0, &written);
}

/* the table holding addr..addr+len writable (D3DMetal keeps its tables in writable data) */
static BOOL ts_writable(void *addr, size_t len)
{
    mach_vm_address_t address = (mach_vm_address_t)addr;
    mach_vm_size_t size;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object;
    uintptr_t page = (uintptr_t)addr & ~(uintptr_t)(getpagesize() - 1);

    if (mach_vm_region(mach_task_self(), &address, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
                       &count, &object))
        return FALSE;
    if (info.protection & VM_PROT_WRITE) return TRUE;
    return !mprotect((void *)page, (uintptr_t)addr + len - page, (info.protection & (PROT_READ | PROT_EXEC)) | PROT_WRITE);
}

/* lock held: slots a and b of D3DMetal class name's table get the hooks */
static void *ts_handle;          /* D3DMetal.framework's */

static BOOL ts_is_d3dmetal(const char *name)
{
    static const char tail[] = "D3DMetal.framework/Versions/A/D3DMetal";
    size_t len = name ? strlen(name) : 0;

    return len >= sizeof(tail) - 1 && !strcmp(name + len - (sizeof(tail) - 1), tail);
}

/* D3DMetal.framework, loaded in the process (privately: not found by dlsym(RTLD_DEFAULT)), or NULL */
static void *ts_d3dmetal(void)
{
    uint32_t i, n;

    if (ts_handle) return ts_handle;
    for (i = 0, n = _dyld_image_count(); i < n; i++)
        if (ts_is_d3dmetal(_dyld_get_image_name(i)))
            return ts_handle = dlopen(_dyld_get_image_name(i), RTLD_LAZY | RTLD_NOLOAD);
    return NULL;
}

static void ts_patch_class(const char *name, unsigned int a, void *hook_a, unsigned int b, void *hook_b)
{
    char symbol[96];
    void **(*get)(void);
    UINT (*size)(void);
    void **vtbl;
    unsigned int i;

    void *d3dmetal = ts_d3dmetal();

    if (!d3dmetal) return;
    snprintf(symbol, sizeof(symbol), "%s_GetVTable", name);
    if (!(get = dlsym(d3dmetal, symbol)) || !(vtbl = get()))
    {
        if (ts.log) fprintf(stderr, "winemac d3d12 timestamps: %s: %s\n", symbol, get ? "no table yet" : "not found");
        return;
    }
    snprintf(symbol, sizeof(symbol), "%s_GetVTableSize", name);
    if ((size = dlsym(d3dmetal, symbol)) && size() <= max(a, b))
    {
        if (ts.log) fprintf(stderr, "winemac d3d12 timestamps: %s's table has only %u entries\n", name, size());
        return;
    }
    if (vtbl[a] == hook_a) return;
    /* a table patched before and put back (D3DMetal setting its tables up again): patched again */
    for (i = 0; i < ts.ntables; i++) if (ts.tables[i].vtbl == vtbl) break;
    if (i == ARRAY_SIZE(ts.tables)) return;
    if (!ts_writable(&vtbl[min(a, b)], (max(a, b) - min(a, b) + 1) * sizeof(void *)))
    {
        fprintf(stderr, "winemac d3d12 timestamps: %s's table %p is read-only\n", name, vtbl);
        return;
    }
    ts.tables[i].vtbl = vtbl;
    ts.tables[i].orig[0] = vtbl[a];
    ts.tables[i].orig[1] = vtbl[b];
    if (i == ts.ntables) __atomic_store_n(&ts.ntables, ts.ntables + 1, __ATOMIC_RELEASE);
    vtbl[a] = hook_a;
    vtbl[b] = hook_b;
    if (ts.log)
    {
        Dl_info info;
        fprintf(stderr, "winemac d3d12 timestamps: %s's table %p (%s) patched, slots %u and %u\n", name, vtbl,
                dladdr(vtbl, &info) && info.dli_sname ? info.dli_sname : "?", a, b);
    }
}

static void ts_patch(void)
{
    if (!ts_enabled()) return;
    pthread_mutex_lock(&ts.lock);
    ts_patch_class("D3D12CommandQueue", TS_QUEUE_FREQUENCY, ts_GetTimestampFrequency,
                   TS_QUEUE_CALIBRATION, ts_GetClockCalibration);
    ts_patch_class("D3D12GraphicsCommandListMPL", TS_LIST_END_QUERY, ts_EndQuery, TS_LIST_RESOLVE, ts_ResolveQueryData);
    ts_patch_class("D3D12GraphicsCommandListMTL", TS_LIST_END_QUERY, ts_EndQuery, TS_LIST_RESOLVE, ts_ResolveQueryData);
    pthread_mutex_unlock(&ts.lock);
}

/* An image was loaded (bound, its initializers not run yet): D3DMetal.framework is patched right away, before
   it makes a device (D3DMetal's Direct3D 12 opens it then; a game asks a queue for the frequency once, early) */
static void ts_image_added(const struct mach_header *header, intptr_t slide)
{
    Dl_info info;

    if (ts_handle || !dladdr(header, &info) || !ts_is_d3dmetal(info.dli_fname)) return;
    ts_handle = dlopen(info.dli_fname, RTLD_LAZY | RTLD_NOLOAD);
    if (ts.log) fprintf(stderr, "winemac d3d12 timestamps: %s loaded\n", info.dli_fname);
    ts_patch();
}

/* winemac starts in a process: patched now if D3DMetal is loaded, else once it is */
void macdrv_d3d12_timestamps_init(void)
{
    if (!ts_enabled()) return;
    ts_patch();
    _dyld_register_func_for_add_image(ts_image_added);
}

typedef LONG LSTATUS;

struct macdrv_functions_t
{
    void (*macdrv_init_display_devices)(BOOL);
    struct d3dmetal_macdrv_win_data* (*get_win_data)(HWND hwnd);
    void (*release_win_data)(struct d3dmetal_macdrv_win_data *data);
    macdrv_window(*macdrv_get_cocoa_window)(HWND hwnd, BOOL require_on_screen);
    macdrv_metal_device (*macdrv_create_metal_device)(void);
    void (*macdrv_release_metal_device)(macdrv_metal_device d);
    macdrv_metal_view (*macdrv_view_create_metal_view)(macdrv_view v, macdrv_metal_device d);
    macdrv_metal_layer (*macdrv_view_get_metal_layer)(macdrv_metal_view v);
    void (*macdrv_view_release_metal_view)(macdrv_metal_view v);
    void (*on_main_thread)(dispatch_block_t b);
    LSTATUS(WINAPI*RegQueryValueExA)(HKEY, LPCSTR, LPDWORD, LPDWORD, BYTE*, LPDWORD);
    LSTATUS(WINAPI*RegSetValueExA)(HKEY, LPCSTR, DWORD, DWORD, const BYTE*, DWORD);
    LSTATUS(WINAPI*RegOpenKeyExA)(HKEY, LPCSTR, DWORD, DWORD, HKEY*);
    LSTATUS(WINAPI*RegCreateKeyExA)(HKEY, LPCSTR, DWORD, LPSTR, DWORD, DWORD, LPSECURITY_ATTRIBUTES, HKEY*, LPDWORD);
    LSTATUS(WINAPI*RegCloseKey)(HKEY);
    BOOL(WINAPI*EnumDisplayMonitors)(HDC,LPRECT,MONITORENUMPROC,LPARAM);
    BOOL(WINAPI*GetMonitorInfoA)(HMONITOR,LPMONITORINFO);
    BOOL(WINAPI*AdjustWindowRectEx)(LPRECT,DWORD,BOOL,DWORD);
    LONG_PTR(WINAPI*GetWindowLongPtrW)(HWND,int);
    BOOL(WINAPI*GetWindowRect)(HWND,LPRECT);
    BOOL(WINAPI*MoveWindow)(HWND,int,int,int,int,BOOL);
    BOOL(WINAPI*SetWindowPos)(HWND,HWND,int,int,int,int,UINT);
    INT(WINAPI*GetSystemMetrics)(INT);
    LONG_PTR(WINAPI*SetWindowLongPtrW)(HWND,INT,LONG_PTR);
};
C_ASSERT(sizeof(struct macdrv_functions_t) == 192);

/* macdrv private window data expected by D3DMetal */
struct d3dmetal_macdrv_win_data
{
    HWND                hwnd;                   /* hwnd that this private data belongs to */
    macdrv_window       cocoa_window;
    macdrv_view         cocoa_view;
    macdrv_view         client_cocoa_view;
    RECT                window_rect;            /* USER window rectangle relative to parent */
    RECT                whole_rect;             /* Mac window rectangle for the whole window relative to parent */
    RECT                client_rect;            /* client area relative to parent */
    int                 pixel_format;           /* pixel format for GL */
    COLORREF            color_key;              /* color key for layered window; CLR_INVALID is not color keyed */
    HANDLE              drag_event;             /* event to signal that Cocoa-driven window dragging has ended */
    unsigned int        on_screen : 1;          /* is window ordered in? (minimized or not) */
    unsigned int        shaped : 1;             /* is window using a custom region shape? */
    unsigned int        layered : 1;            /* is window layered and with valid attributes? */
    unsigned int        ulw_layered : 1;        /* has UpdateLayeredWindow() been called for window? */
    unsigned int        per_pixel_alpha : 1;    /* is window using per-pixel alpha? */
    unsigned int        minimized : 1;          /* is window minimized? */
    void *              padding[2];             /* used to be struct window_surface* surface/unminimized_surface */
};

C_ASSERT(sizeof(struct d3dmetal_macdrv_win_data) == 120);

void OnMainThread(dispatch_block_t block);
static void cf_client_surface_release(CFAllocatorRef allocator, const void *client_surface);

static void my_macdrv_init_display_devices(BOOL p1)
{
    TRACE("macdrv_init_display_devices %d - no-op\n", p1);
}

static struct d3dmetal_macdrv_win_data *my_get_win_data(HWND hwnd)
{
    struct macdrv_win_data *data;
    struct d3dmetal_macdrv_win_data *d3dm_data;
    struct macdrv_client_surface *client_surface;
    TRACE("get_win_data %p\n", hwnd);

    /* Creating a client surface on each call to get_win_data() means it's no longer idempotent,
     * but D3DMetal/DXMT both call it only when creating a new DXGI swapchain.
     * They do:
     * get_win_data() -> create_metal_device() -> create_metal_view() -> get_metal_layer() -> release_win_data()
     */
    {
        struct client_surface *base = macdrv_CreateClientSurface(hwnd, 0, FALSE);
        client_surface = base ? impl_from_client_surface(base) : NULL;
    }
    if (!client_surface) return NULL;

    /* get_win_data() needs to happen after client_surface creation to avoid deadlocks */
    data = get_win_data(hwnd);
    if (!data)
    {
        client_surface_release((struct client_surface *)client_surface);
        return NULL;
    }

    macdrv_set_view_d3dmetal_client_surface(client_surface->cocoa_view, &client_surface->client);

    if (!data->d3dmetal_client_surfaces)
    {
        static const CFArrayCallBacks callbacks = { .release = cf_client_surface_release };
        data->d3dmetal_client_surfaces = CFArrayCreateMutable(NULL, 0, &callbacks);
    }
    CFArrayAppendValue(data->d3dmetal_client_surfaces, client_surface);

    d3dm_data = calloc(1, sizeof(*d3dm_data));

    d3dm_data->hwnd = data->hwnd;
    d3dm_data->cocoa_window = data->cocoa_window;
    /* cocoa_view is no longer present in macdrv_win_data. D3DMetal doesn't use it. */
    d3dm_data->client_cocoa_view = client_surface->cocoa_view;
    d3dm_data->window_rect = data->rects.window;
    d3dm_data->whole_rect = data->rects.visible;
    d3dm_data->client_rect = data->rects.client;
    d3dm_data->pixel_format = data->pixel_format;
    /* color_key is no longer present in macdrv_win_data. Assume D3DMetal doesn't use it. */
    d3dm_data->drag_event = data->drag_event;
    d3dm_data->on_screen = data->on_screen;
    d3dm_data->shaped = data->shaped;
    d3dm_data->layered = data->layered;
    d3dm_data->ulw_layered = data->ulw_layered;
    d3dm_data->per_pixel_alpha = data->per_pixel_alpha;
    d3dm_data->minimized = data->minimized;
    /* swap_interval is no longer present in macdrv_win_data. Assume D3DMetal doesn't use it. */
    /* surface/unminimized_surface are no longer present in macdrv_win_data. Assume D3DMetal doesn't use it. */
    d3dm_data->padding[0] = data;

    return d3dm_data;
}

static void my_release_win_data(struct d3dmetal_macdrv_win_data *data)
{
    TRACE("release_win_data %p\n", data);

    if (!data)
        return;

    release_win_data(data->padding[0]);
    free(data);
}

static macdrv_window my_macdrv_get_cocoa_window(HWND hwnd, BOOL require_on_screen)
{
    TRACE("macdrv_get_cocoa_window %p %d\n", hwnd, require_on_screen);
    return macdrv_get_cocoa_window(hwnd, require_on_screen);
}

static macdrv_metal_device my_macdrv_create_metal_device(void)
{
    TRACE("macdrv_create_metal_device\n");
    ts_patch();  /* WINEMAC_D3D12_TIMESTAMPS */
    return macdrv_create_metal_device();
}

static void my_macdrv_release_metal_device(macdrv_metal_device d)
{
    TRACE("macdrv_release_metal_device %p\n", d);
    macdrv_release_metal_device(d);
}

static macdrv_metal_view my_macdrv_view_create_metal_view(macdrv_view v, macdrv_metal_device d)
{
    TRACE("macdrv_view_create_metal_view %p %p\n", v, d);
    return macdrv_view_create_metal_view(v, d);
}

static macdrv_metal_layer my_macdrv_view_get_metal_layer(macdrv_metal_view v)
{
    TRACE("macdrv_view_get_metal_layer %p\n", v);
    return macdrv_view_get_metal_layer(v);
}

static void my_macdrv_view_release_metal_view(macdrv_metal_view v)
{
    TRACE("macdrv_view_release_metal_view %p\n", v);
    return macdrv_view_release_metal_view(v);
}

static void my_OnMainThread(dispatch_block_t b)
{
    TRACE("OnMainThread %p\n", b);
    OnMainThread(b);
}


static LSTATUS WINAPI my_RegQueryValueExA(HKEY p1, LPCSTR p2, LPDWORD p3, LPDWORD p4, BYTE* p5, LPDWORD p6)
{
    LSTATUS result;
    void *ret_ptr;
    ULONG ret_len;
    struct regqueryvalueexa_params params =
    {
        .dispatch = {.callback = regqueryvalueexa_callback},
        .hkey = HandleToUlong(p1),
        .name = (UINT_PTR)p2,
        .reserved = (UINT_PTR)p3,
        .type = (UINT_PTR)p4,
        .data = (UINT_PTR)p5,
        .count = (UINT_PTR)p6,
        .result = (UINT_PTR)&result,
    };

    TRACE("RegQueryValueExA %p %s %p %p %p %p\n", p1, p2, p3, p4, p5, p6);

    KeUserDispatchCallback(&params.dispatch, sizeof(params), &ret_ptr, &ret_len);

    return result;
}

static LSTATUS WINAPI my_RegSetValueExA(HKEY p1, LPCSTR p2, DWORD p3, DWORD p4, const BYTE* p5, DWORD p6)
{
    LSTATUS result;
    void *ret_ptr;
    ULONG ret_len;
    struct regsetvalueexa_params params =
    {
        .dispatch = {.callback = regsetvalueexa_callback},
        .hkey = HandleToUlong(p1),
        .name = (UINT_PTR)p2,
        .reserved = p3,
        .type = p4,
        .data = (UINT_PTR)p5,
        .count = p6,
        .result = (UINT_PTR)&result,
    };

    TRACE("RegSetValueExA %p %s(%p) %d %p %d\n", p1, p2, p2, p4, p5, p6);

    KeUserDispatchCallback(&params.dispatch, sizeof(params), &ret_ptr, &ret_len);

    return result;
}

static LSTATUS WINAPI my_RegOpenKeyExA(HKEY p1, LPCSTR p2, DWORD p3, DWORD p4, HKEY* p5)
{
    LSTATUS result;
    void *ret_ptr;
    ULONG ret_len;
    struct regcreateopenkeyexa_params params =
    {
        .dispatch = {.callback = regcreateopenkeyexa_callback},
        .create = 0,
        .hkey = HandleToUlong(p1),
        .name = (UINT_PTR)p2,
        .options = p3,
        .access = p4,
        .retkey = (UINT_PTR)p5,
        .result = (UINT_PTR)&result,
    };

    TRACE("RegOpenKeyExA %p %s\n", p1, p2);

    KeUserDispatchCallback(&params.dispatch, sizeof(params), &ret_ptr, &ret_len);

    return result;
}

static LSTATUS WINAPI my_RegCreateKeyExA(HKEY p1, LPCSTR p2, DWORD p3, LPSTR p4, DWORD p5, DWORD p6, LPSECURITY_ATTRIBUTES p7, HKEY* p8, LPDWORD p9)
{
    LSTATUS result;
    void *ret_ptr;
    ULONG ret_len;
    struct regcreateopenkeyexa_params params =
    {
        .dispatch = {.callback = regcreateopenkeyexa_callback},
        .create = 1,
        .hkey = HandleToUlong(p1),
        .name = (UINT_PTR)p2,
        .reserved = p3,
        .class = (UINT_PTR)p4,
        .options = p5,
        .access = p6,
        .security = (UINT_PTR)p7,
        .retkey = (UINT_PTR)p8,
        .disposition = (UINT_PTR)p9,
        .result = (UINT_PTR)&result,
    };

    TRACE("RegCreateKeyExA %p %s\n", p1, p2);

    KeUserDispatchCallback(&params.dispatch, sizeof(params), &ret_ptr, &ret_len);

    return result;
}

static LSTATUS WINAPI DECLSPEC_HOTPATCH d3dm_RegCloseKey( HKEY hkey )
{
    if (!hkey) return ERROR_INVALID_HANDLE;
    if (hkey >= (HKEY)0x80000000) return ERROR_SUCCESS;
    return RtlNtStatusToDosError( NtClose( hkey ) );
}

static LSTATUS WINAPI my_RegCloseKey(HKEY hkey)
{
    TRACE("RegCloseKey %p\n", hkey);
    return d3dm_RegCloseKey(hkey);
}

static BOOL WINAPI my_EnumDisplayMonitors(HDC h, LPRECT p2, MONITORENUMPROC p3, LPARAM p4)
{
    TRACE("EnumDisplayMonitors %p %p %p %ld\n", h, p2, p3, p4);
    return NtUserEnumDisplayMonitors(h, p2, p3, p4);
}

static BOOL WINAPI my_GetMonitorInfoA(HMONITOR monitor, LPMONITORINFO info)
{
    MONITORINFOEXW miW;
    BOOL ret;

    TRACE("GetMonitorInfoA %p %p\n", monitor, info);

    if (info->cbSize == sizeof(MONITORINFO)) return NtUserGetMonitorInfo( monitor, info );
    if (info->cbSize != sizeof(MONITORINFOEXA)) return FALSE;

    miW.cbSize = sizeof(miW);
    ret = NtUserGetMonitorInfo( monitor, (MONITORINFO *)&miW );
    if (ret)
    {
        MONITORINFOEXA *miA = (MONITORINFOEXA *)info;
        ULONG size;
        miA->rcMonitor = miW.rcMonitor;
        miA->rcWork = miW.rcWork;
        miA->dwFlags = miW.dwFlags;
        RtlUnicodeToUTF8N(miA->szDevice, sizeof(miA->szDevice), &size, miW.szDevice, lstrlenW(miW.szDevice) * sizeof(WCHAR));
    }
    return ret;
}

static BOOL WINAPI my_AdjustWindowRectEx(LPRECT p1,DWORD p2,BOOL p3,DWORD p4)
{
    TRACE("AdjustWindowRectEx %p %u %d %u\n", p1, p2, p3, p4);
    return NtUserAdjustWindowRect(p1, p2, p3, p4, NtUserGetSystemDpiForProcess(NULL));
}

static LONG_PTR WINAPI my_GetWindowLongPtrW(HWND h,int nIndex)
{
    TRACE("GetWindowLongPtrW %p\n", h);
    /* ignore possibility of DWLP_DLGPROC */
    return NtUserGetWindowLongPtrW(h, nIndex);
}

static BOOL WINAPI my_GetWindowRect(HWND h, LPRECT rect)
{
    TRACE("GetWindowRect %p %p\n", h, rect);
    return NtUserGetWindowRect(h, rect, NtUserGetWinMonitorDpi(h, MDT_DEFAULT));
}

static BOOL WINAPI my_MoveWindow(HWND h, int X,int Y,int nWidth,int nHeight,BOOL bRepaint)
{
    TRACE("MoveWindow %p %d %d %d %d %d\n", h, X, Y, nWidth, nHeight, bRepaint);
    return NtUserMoveWindow(h, X, Y, nWidth, nHeight, bRepaint);
}

static BOOL WINAPI my_SetWindowPos(HWND h,HWND h2,int x,int y,int cx,int cy,UINT flags)
{
    TRACE("SetWindowPos %p %p %d %d %d %d %u\n", h, h2, x, y, cx, cy, flags);
    return NtUserSetWindowPos(h, h2, x, y, cx, cy, flags);
}

static INT WINAPI my_GetSystemMetrics(INT index)
{
    TRACE("GetSystemMetrics %d\n", index);
    return NtUserGetSystemMetrics( index );
}

static LONG_PTR WINAPI my_SetWindowLongPtrW(HWND hwnd, INT offset, LONG_PTR newval)
{
    TRACE("SetWindowLongPtrW %p %d %ld\n", hwnd, offset, newval);
    /* ignore possibility of DWLP_DLGPROC */
    return NtUserSetWindowLongPtr( hwnd, offset, newval, FALSE );
}

DECLSPEC_EXPORT struct macdrv_functions_t macdrv_functions =
{
    &my_macdrv_init_display_devices,
    &my_get_win_data,
    &my_release_win_data,
    &my_macdrv_get_cocoa_window,
    &my_macdrv_create_metal_device,
    &my_macdrv_release_metal_device,
    &my_macdrv_view_create_metal_view,
    &my_macdrv_view_get_metal_layer,
    &my_macdrv_view_release_metal_view,
    &my_OnMainThread,
    &my_RegQueryValueExA,
    &my_RegSetValueExA,
    &my_RegOpenKeyExA,
    &my_RegCreateKeyExA,
    &my_RegCloseKey,
    &my_EnumDisplayMonitors,
    &my_GetMonitorInfoA,
    &my_AdjustWindowRectEx,
    &my_GetWindowLongPtrW,
    &my_GetWindowRect,
    &my_MoveWindow,
    &my_SetWindowPos,
    &my_GetSystemMetrics,
    &my_SetWindowLongPtrW,
};

void macdrv_client_surface_presented(const macdrv_event *event)
{
    TRACE("client_surface %p\n", event->client_surface_presented.client_surface);

    client_surface_present(event->client_surface_presented.client_surface);
    macdrv_pace_note_window_thread();
}

static void cf_client_surface_release(CFAllocatorRef allocator, const void *client_surface)
{
    client_surface_release((struct client_surface *)client_surface);
}

#endif
